param([switch]$CleanupOnly, [string]$Worker, [switch]$NativeArgv,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Values)

if ($NativeArgv) {
    $nativeArguments = [Environment]::GetCommandLineArgs()
    $start = [array]::IndexOf($nativeArguments, '-NativeArgv') + 1
    ConvertTo-Json -InputObject @($nativeArguments[$start..($nativeArguments.Length - 1)]) -Compress
    exit 23
}

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$setup = Join-Path $root 'Environment\ENVIRONMENT-MONEY-INSTALL\04.Setup02.ps1'
$bootstrap = Join-Path $root 'Environment\ENVIRONMENT-MONEY-INSTALL\03.Setup01.ps1'
$cleanup = Join-Path $root 'Scripts\Cleanup.ps1'
function Assert($Condition, [string]$Message) {
    if (-not $Condition) { Write-Host "FAIL: $Message"; exit 1 }
}
function Import-WslFunctions([string]$Path) {
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    Assert ($errors.Count -eq 0) "parse $Path"
    foreach ($node in $ast.EndBlock.Statements) {
        if ($node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            ($node.Name -match 'Wsl|ProtectedInstaller')) {
            . ([scriptblock]::Create($node.Extent.Text))
            Set-Item "Function:\script:$($node.Name)" (Get-Item "Function:\$($node.Name)").ScriptBlock
        }
    }
}
function Add-StepWarning { param($Item, $Message, $Status); $script:warnings.Add("$Item`: $Message") }
function Show-Success { param($Message); $script:successes.Add($Message) }
function Show-Info { param($Message, $Emoji) }
$script:warnings = [Collections.Generic.List[string]]::new()
$script:successes = [Collections.Generic.List[string]]::new()

if ($Worker) {
    $ErrorActionPreference = 'SilentlyContinue'
    Import-WslFunctions $cleanup
    Assert ([bool](Get-Command Invoke-WslcImageCleanup -ErrorAction SilentlyContinue)) 'standalone image-only cleanup exists'
    if ($Worker -like 'metadata-*') {
        function Test-WslcProtectedPath { param($Path); return ($Worker -ne 'metadata-acl') }
        function Get-Item {
            param($LiteralPath, $ErrorAction)
            if ($Worker -eq 'metadata-throw') { throw 'injected metadata error' }
            [pscustomobject]@{ VersionInfo = [pscustomobject]@{ FileVersion = $(if ($Worker -eq 'metadata-version') { '2.6.0.0' } else { '2.6.1.0' }) } }
        }
        function Get-AuthenticodeSignature {
            param($LiteralPath, $ErrorAction)
            $certificate = [pscustomobject]@{ Subject = $(if ($Worker -eq 'metadata-publisher') { 'CN=Other, O=Other' } else { 'CN=Gerardo Grignoli, O=Gerardo Grignoli' }) }
            $certificate | Add-Member ScriptMethod GetNameInfo { param($Type, $Issuer); 'Gerardo Grignoli' }
            [pscustomobject]@{ Status = 'Valid'; SignerCertificate = $certificate }
        }
        $accepted = Test-WslcGsudoCopy -Directory 'fixture' -Executable 'fixture.exe'
        Assert ($accepted -eq ($Worker -eq 'metadata-valid')) "actual publisher/version/ACL gate: $Worker"
        Assert ($ErrorActionPreference -eq 'SilentlyContinue') 'trust helper preserves caller preference'
        exit 0
    }
    $script:nativeCalls = [Collections.Generic.List[object]]::new()
    $script:removed = 0
    $script:copies = 0
    function Get-WslcExecutable { 'C:\Program Files\WSL\wslc.exe' }
    function Read-Host { 'y' }
    function Get-WslcIdentity { [pscustomobject]@{ Sid = 'fixture-sid'; IsAdministrator = $true } }
    function Get-Command { param($Name, $CommandType, $ErrorAction); [pscustomobject]@{ Source = 'C:\fixture\gsudo.exe' } }
    function New-WslcProtectedGsudoCopy {
        param($SourcePath)
        $script:copies++
        if ($Worker -eq 'trust-null') { return $null }
        if ($Worker -eq 'trust-array') { return @('noise', [pscustomobject]@{ Directory = 'C:\fixture'; Executable = 'C:\fixture\gsudo.exe' }) }
        if ($Worker -eq 'trust-throw') { throw 'injected trust failure' }
        [pscustomobject]@{ Directory = 'C:\fixture'; Executable = 'C:\fixture\gsudo.exe' }
    }
    function Remove-WslcProtectedGsudoCopy { param($Copy); if ($Copy) { $script:removed++ } }
    function Invoke-WslcProcess {
        param($Executable, $ArgumentList, $TimeoutSeconds)
        $script:nativeCalls.Add(@($ArgumentList))
        if ($ArgumentList -contains '-EncodedCommand') {
            $text = '{"Sid":"fixture-sid","IsAdministrator":false}'
            if ($Worker -eq 'wrong-sid') { $text = '{"Sid":"other","IsAdministrator":false}' }
            if ($Worker -eq 'still-admin') { $text = '{"Sid":"fixture-sid","IsAdministrator":true}' }
            if ($Worker -eq 'bad-json') { $text = 'broken' }
            [pscustomobject]@{ ExitCode = 0; StdOut = $text; StdErr = '' }
        } else {
            Assert (($ArgumentList[-4..-1] -join ' ') -eq 'image prune --all --force') 'cleanup must only prune images'
            [pscustomobject]@{ ExitCode = $(if ($Worker -eq 'prune-failed') { 17 } else { 0 }); StdOut = ''; StdErr = '' }
        }
    }
    if ($Worker -eq 'declined') { function Read-Host { 'n' } }
    $messages = @(Invoke-WslcImageCleanup 6>&1 | ForEach-Object { "$_" })
    $expectedCalls = switch ($Worker) {
        'declined' { 0 }
        'trust-null' { 0 }
        'trust-array' { 0 }
        'trust-throw' { 0 }
        'wrong-sid' { 1 }
        'still-admin' { 1 }
        'bad-json' { 1 }
        default { 2 }
    }
    Assert ($nativeCalls.Count -eq $expectedCalls) "fail-closed $Worker native boundary"
    Assert ($ErrorActionPreference -eq 'SilentlyContinue') 'caller preference is unchanged'
    Assert (($messages -match 'WSLc image cleanup completed').Count -eq [int]($Worker -eq 'success')) 'native failure never prints success'
    if ($Worker -eq 'declined') { Assert ($copies -eq 0) 'decline does not create privileged copy' }
    if ($Worker -in @('success','prune-failed','wrong-sid','still-admin','bad-json')) { Assert ($removed -eq 1) 'success and failed identity/prune clean owning copy' }
    exit 0
}

if (-not $CleanupOnly) {
    Import-WslFunctions $bootstrap
    Assert ([bool](Get-Command Get-WslcExecutable -ErrorAction SilentlyContinue)) 'bootstrap exposes verified WSLc prerequisite'
    function Test-WslcMicrosoftBinary { param($Path); return $script:trusted }
    function Invoke-WslcProcess {
        param($Executable, $ArgumentList, $TimeoutSeconds)
        Assert (($ArgumentList -join ' ') -eq 'version') 'prerequisite must not start a session'
        [pscustomobject]@{ ExitCode = $script:versionExit; StdOut = $script:versionText; StdErr = '' }
    }
    foreach ($case in @(
        @{ Trusted = $false; Exit = 0; Text = 'wslc 3.0.5.0'; Accepted = $false },
        @{ Trusted = $true; Exit = 0; Text = 'wslc 2.9.3.0'; Accepted = $false },
        @{ Trusted = $true; Exit = 9; Text = 'wslc 3.0.5.0'; Accepted = $false },
        @{ Trusted = $true; Exit = 0; Text = 'not a version'; Accepted = $false },
        @{ Trusted = $true; Exit = 0; Text = 'wslc 3.0.5.0'; Accepted = $true }
    )) {
        $script:trusted = $case.Trusted; $script:versionExit = $case.Exit; $script:versionText = $case.Text
        $actual = Get-WslcExecutable
        Assert ((-not [string]::IsNullOrWhiteSpace($actual)) -eq $case.Accepted) "version/trust gate: trusted=$($case.Trusted), actual=[$actual], expected=$($case.Accepted); $($script:warnings -join '; ')"
    }
    Write-Host 'PASS prerequisite trust, minimum version and native failure'

    Import-WslFunctions $setup
    Assert ([bool](Get-Command Start-WslDevContainer -ErrorAction SilentlyContinue)) 'native WSLc dev-container setup exists'
    $script:calls = [Collections.Generic.List[object]]::new()
    $inspectFixture = @'
[{"Id":"id-postgres","Name":"/postgres","Created":"2026-01-01T00:00:00Z","Image":"sha256:fixture","State":{"Status":"running","Running":true,"ExitCode":0,"StartedAt":"","FinishedAt":""},"HostConfig":{"NetworkMode":"bridge","Memory":0,"NanoCpus":0,"Ulimits":[],"RestartPolicy":{"Name":"always","MaximumRetryCount":0},"CapAdd":[],"CapDrop":[]},"Config":{"Image":"docker.io/library/postgres:latest","Env":["POSTGRES_PASSWORD=fixture"],"Cmd":null,"Entrypoint":null,"User":"","WorkingDir":"","StopTimeout":null,"Healthcheck":null,"Labels":{}},"Ports":{"5432/tcp":[{"HostIp":"0.0.0.0","HostPort":"5432"}]},"Mounts":[{"Type":"volume","Name":"postgres-data","Source":"/fixture","Destination":"/var/lib/postgresql","ReadWrite":true}],"Labels":{},"NetworkSettings":{"Networks":{}}}]
'@
    function Invoke-WslcCommand {
        param($Executable, $ArgumentList, $TimeoutSeconds)
        $script:calls.Add(@($ArgumentList))
        $text = ''
        if ($ArgumentList[1] -eq 'list') { $text = $script:listText; $code = $script:listExit }
        elseif ($ArgumentList[1] -eq 'inspect') { $text = $script:inspectText; $code = $script:inspectExit }
        else { $code = $script:mutationExit }
        [pscustomobject]@{ ExitCode = $code; StdOut = $text; StdErr = '' }
    }
    $run = @('-p','0.0.0.0:5432:5432','--name','postgres','-v','postgres-data:/var/lib/postgresql','-d','--restart','always','docker.io/library/postgres:latest')
    foreach ($case in @(
        @{ List = ''; Exit = 23; Mutation = ''; Warning = $true },
        @{ List = 'broken'; Exit = 0; Mutation = ''; Warning = $true },
        @{ List = '[]'; Exit = 0; Mutation = ''; Warning = $true },
        @{ List = '{"Names":"postgres-other","ID":"other","Image":"other","State":"running"}'; Exit = 0; Mutation = 'run'; Warning = $false },
        @{ List = '{"Names":"postgres","ID":"id-postgres","Image":"docker.io/library/postgres:latest","State":"running"}'; Exit = 0; Mutation = ''; Warning = $false },
        @{ List = '{"Names":"postgres","ID":"id-postgres","Image":"docker.io/library/postgres:latest","State":"exited"}'; Exit = 0; Mutation = 'start'; Warning = $false }
    )) {
        $script:listText = $case.List; $script:listExit = $case.Exit
        $script:inspectText = $inspectFixture; $script:inspectExit = 0; $script:mutationExit = 0
        if ($case.Mutation -eq 'start') {
            $script:inspectText = $inspectFixture.Replace('"Status":"running","Running":true','"Status":"exited","Running":false')
        }
        $calls.Clear(); $warnings.Clear()
        Start-WslDevContainer -Executable 'fixture' -Name 'postgres' -RunArgs $run
        $mutations = @($calls | Where-Object { $_[1] -in @('run','start','rm','stop') })
        Assert ($mutations.Count -eq [int](-not [string]::IsNullOrEmpty($case.Mutation))) "only intended mutation for $($case.List)"
        if ($mutations.Count) { Assert ($mutations[0][1] -eq $case.Mutation) 'stopped starts; absent creates' }
        Assert (($warnings.Count -gt 0) -eq $case.Warning) 'query errors must warn, never create'
    }
    foreach ($broken in @(
        $inspectFixture.Replace('"Name":"always"','"Name":"no"'),
        $inspectFixture.Replace('"0.0.0.0"','"127.0.0.1"'),
        $inspectFixture.Replace('/var/lib/postgresql"','/var/lib/postgresql/data"'),
        $inspectFixture.Replace('docker.io/library/postgres:latest','docker.io/library/postgres:17'),
        '{}', '[]'
    )) {
        $script:listText = '{"Names":"postgres","ID":"id-postgres","Image":"docker.io/library/postgres:latest","State":"exited"}'
        $script:listExit = 0; $script:inspectText = $broken
        $calls.Clear(); $warnings.Clear()
        Start-WslDevContainer -Executable 'fixture' -Name 'postgres' -RunArgs $run
        Assert (@($calls | Where-Object { $_[1] -in @('run','start','rm','stop') }).Count -eq 0) 'incompatible containers are never mutated'
        Assert ($warnings.Count -gt 0) 'incompatible inspect requires manual action'
    }
    $script:inspectText = $inspectFixture; $script:inspectExit = 9
    $calls.Clear(); $warnings.Clear()
    Start-WslDevContainer -Executable 'fixture' -Name 'postgres' -RunArgs $run
    Assert ($calls.Count -eq 2 -and $warnings.Count -eq 1) 'failed inspect cannot start'
    $script:listText = ''; $script:inspectExit = 0; $script:mutationExit = -1
    $calls.Clear(); $warnings.Clear(); $successes.Clear()
    Start-WslDevContainer -Executable 'fixture' -Name 'postgres' -RunArgs $run
    Assert ($warnings.Count -eq 1 -and $successes.Count -eq 0 -and $calls.Count -eq 2) 'failed/timed-out run warns without retry'
    Write-Host 'PASS exact NDJSON names, idempotency, incompatible inspect and mutation failures'

    Import-WslFunctions $setup
    $script:initialized = 0; $script:disposed = 0
    $script:created = [Collections.Generic.List[object]]::new()
    function Initialize-WslcContext {
        $script:initialized++
        $script:WslcContext = [pscustomobject]@{ Copy = [pscustomobject]@{ Directory = 'fixture'; Executable = 'fixture.exe' } }
        return $true
    }
    function Remove-WslcProtectedGsudoCopy { param($Copy); if ($Copy) { $script:disposed++ } }
    function Invoke-WslcCommand {
        param($Executable, $ArgumentList, $TimeoutSeconds)
        Assert ($TimeoutSeconds -eq 300 -and $ArgumentList[1] -eq 'list') 'first runtime is bounded container-list readiness, not system info'
        [pscustomobject]@{ ExitCode = $script:readyExit; StdOut = $script:readyText; StdErr = '' }
    }
    function Start-WslDevContainer { param($Executable, $Name, $RunArgs); $script:created.Add([pscustomobject]@{ Name = $Name; Arguments = $RunArgs }) }
    $oldHost = $env:COMPUTERNAME
    try {
        $env:COMPUTERNAME = 'THIN-FIXTURE'
        Install-WslDevContainers -Executable 'fixture.exe'
        Assert ($initialized -eq 0 -and $created.Count -eq 0) 'thin hosts do not start a DB session'
        $env:COMPUTERNAME = 'MONEY-SLS2'
        foreach ($readiness in @(@{ Exit = 9; Text = '' }, @{ Exit = 0; Text = 'bad json' })) {
            $script:readyExit = $readiness.Exit; $script:readyText = $readiness.Text
            $warnings.Clear()
            Install-WslDevContainers -Executable 'fixture.exe'
            Assert ($created.Count -eq 0 -and $warnings.Count -eq 1) 'failed readiness skips all DB mutations'
            Assert ($null -eq $script:WslcContext) 'failed readiness clears launcher cache'
        }
        $script:readyExit = 0; $script:readyText = ''
        Install-WslDevContainers -Executable 'fixture.exe'
        Assert ($created.Count -eq 3 -and $disposed -eq 3) 'successful setup owns and cleans one bridge per run'
        foreach ($spec in @(
            @{ Name = 'mssql2025'; Port = '0.0.0.0:1433:1433'; Image = 'mcr.microsoft.com/mssql/server:2025-latest'; Volume = 'mssql2025-data:/var/opt/mssql' },
            @{ Name = 'redis'; Port = '0.0.0.0:6379:6379'; Image = 'docker.io/library/redis:latest'; Volume = $null },
            @{ Name = 'postgres'; Port = '0.0.0.0:5432:5432'; Image = 'docker.io/library/postgres:latest'; Volume = 'postgres-data:/var/lib/postgresql' }
        )) {
            $actualSpec = @($created | Where-Object { $_.Name -ceq $spec.Name })[0].Arguments
            Assert ($actualSpec[-1] -ceq $spec.Image -and $actualSpec -contains $spec.Port -and
                $actualSpec[[array]::IndexOf($actualSpec, '--restart') + 1] -ceq 'always') "$($spec.Name) run contract"
            if ($spec.Volume) { Assert ($actualSpec -contains $spec.Volume) "$($spec.Name) named mount" }
            else { Assert ($actualSpec -notcontains '-v') 'redis gains no additional volume' }
        }
    } finally { $env:COMPUTERNAME = $oldHost }
    Write-Host 'PASS host policy, session readiness, DB arguments and bridge lifetime'
}

Import-WslFunctions $cleanup
$arguments = @('space value', 'quote"value', 'amp&value', 'percent%value', 'dollar$value', 'backslash\')
$native = Invoke-WslcProcess -Executable (Get-Process -Id $PID).Path -ArgumentList (
    @('-NoProfile','-NonInteractive','-File',$PSCommandPath,'-NativeArgv') + $arguments) -TimeoutSeconds 30
Assert ($native.ExitCode -eq 23) 'native argv fixture preserves exit code'
$received = $native.StdOut | ConvertFrom-Json
Assert ($received.Count -eq $arguments.Count) "native argv preserves argument boundaries: $($native.StdOut)"
for ($i = 0; $i -lt $arguments.Count; $i++) { Assert ($received[$i] -ceq $arguments[$i]) "native argv index $i" }
Write-Host 'PASS real native argv and exit-code forwarding'
$sleep = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('Start-Sleep -Seconds 10'))
$watch = [Diagnostics.Stopwatch]::StartNew()
$timeout = Invoke-WslcProcess -Executable (Get-Process -Id $PID).Path -ArgumentList @('-NoProfile','-NonInteractive','-EncodedCommand',$sleep) -TimeoutSeconds 1
Assert ($timeout.ExitCode -eq -1 -and $watch.Elapsed.TotalSeconds -lt 8) 'CLI timeout returns promptly without waiting for backend cancellation'

foreach ($scenario in @('metadata-acl','metadata-publisher','metadata-version','metadata-throw','metadata-valid',
    'declined','trust-null','trust-array','trust-throw','wrong-sid','still-admin','bad-json','prune-failed','success')) {
    $hostExe = (Get-Process -Id $PID).Path
    & $hostExe -NoProfile -NonInteractive -File $PSCommandPath -CleanupOnly -Worker $scenario
    Assert ($LASTEXITCODE -eq 0) "isolated SilentlyContinue worker: $scenario"
}
Write-Host 'PASS isolated cleanup workers: refusal, trust, identity and native failures'
