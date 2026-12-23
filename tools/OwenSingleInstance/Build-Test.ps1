$ErrorActionPreference = 'Stop'
$compiler = "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
$source = Join-Path $PSScriptRoot 'OwenSingleInstance.cs'
$testDir = Join-Path $PSScriptRoot ('simulation-' + [guid]::NewGuid().ToString('N').Substring(0,8))
$null = New-Item -ItemType Directory -Path $testDir
$mock = Join-Path $testDir 'MockOwenEditor.exe'
$testApp = Join-Path $testDir 'TestLauncher.exe'
$stop = Join-Path $testDir 'close'
$status = Join-Path $testDir 'status.txt'
$mockSource = Join-Path $testDir 'Mock.cs'
@'
using System;
using System.IO;
using System.Threading;
class Test {
    static void Main(string[] args) {
        string dir=AppDomain.CurrentDomain.BaseDirectory;
        File.AppendAllText(Path.Combine(dir,"starts.txt"),string.Join(" ",args)+"\n");
        for(int i=0;i<600 && !File.Exists(Path.Combine(dir,"close"));i++) Thread.Sleep(100);
    }
}
'@ | Set-Content -LiteralPath $mockSource -Encoding utf8
& $compiler /nologo /target:winexe /platform:x64 /codepage:65001 "/out:$mock" $mockSource
if ($LASTEXITCODE) {throw 'mock build failed'}
& $compiler /nologo /target:winexe /platform:x64 /codepage:65001 /define:SIMULATION "/out:$testApp" $source
if ($LASTEXITCODE) {throw 'test build failed'}
function Wait-OwenTestState([string]$Expected) {
    for ($i=0; $i -lt 100; $i++) {
        $s=Get-Content -LiteralPath $status -ErrorAction SilentlyContinue
        if ($s -like "$Expected *") { Write-Output $s; return }
        Start-Sleep -Milliseconds 100
    }
    throw "Timeout waiting for $Expected (last state $s)"
}
function Assert-OwenTestCount([int]$Expected) {
    $count=@(Get-Content -LiteralPath (Join-Path $testDir 'starts.txt')).Count
    if ($count -ne $Expected) {throw "Unexpected starts: $count"}
}
function Assert-OwenTestExit($Guard) {
    $null=New-Item -ItemType File -Path $stop
    if (!$Guard.WaitForExit(5000) -or $Guard.ExitCode -ne 0) {throw 'Guard did not exit with editor'}
    if (Test-Path -LiteralPath $status) {throw 'Stale status after exit'}
    Write-Output "Guard exited with mock, PID $($Guard.Id)"
    Remove-Item -LiteralPath $stop
}
try {
    foreach ($arg in '--watch','missing.owle') {
        $invalid=Start-Process -FilePath $testApp -ArgumentList $arg -PassThru -WindowStyle Hidden
        if (!$invalid.WaitForExit(5000) -or $invalid.ExitCode -ne 3 -or (Test-Path -LiteralPath $status)) {throw 'Invalid invocation remained running'}
    }
    $launchers=1..6 | ForEach-Object {Start-Process -FilePath $testApp -PassThru -WindowStyle Hidden}
    Wait-OwenTestState 'LOCKED'
    $watcherId=[int]((Get-Content -LiteralPath $status).Split(' ')[2])
    $primary=@($launchers | Where-Object Id -eq $watcherId)
    if ($primary.Count -ne 1 -or $primary[0].HasExited) { throw 'No primary guard' }
    foreach($launcher in $launchers) {
        if ($launcher.Id -ne $watcherId -and (!$launcher.WaitForExit(7000) -or $launcher.ExitCode -ne 2)) {throw 'Duplicate not rejected'}
    }
    Assert-OwenTestCount 1
    try {
        $null=Start-Process -FilePath $mock -WindowStyle Hidden -ErrorAction Stop
        throw 'Direct launch was not blocked'
    } catch {
        $err=$_.Exception
        while ($err.InnerException) {$err=$err.InnerException}
        if ($err.NativeErrorCode -ne 32 -and $_.Exception.Message -notmatch 'занят другим процессом|used by another process') {throw}
        'Direct duplicate blocked'
    }
    $project=Join-Path $testDir 'Example file.owle'
    $null=New-Item -ItemType File -Path $project
    $client=Start-Process -FilePath $testApp -ArgumentList ('"'+$project+'"') -WindowStyle Hidden -PassThru
    if (!$client.WaitForExit(7000)) {throw 'duplicate timeout'}
    if($client.ExitCode -ne 2){throw 'duplicate project launch failed'}
    Assert-OwenTestCount 1
    Assert-OwenTestExit $primary[0]
    $client=Start-Process -FilePath $testApp -ArgumentList ('"'+$project+'"') -WindowStyle Hidden -PassThru
    Wait-OwenTestState 'LOCKED'
    if ($client.HasExited -or (Get-Content -LiteralPath $status) -notlike "LOCKED * $($client.Id)") {throw 'New guard missing'}
    Assert-OwenTestCount 2
    if ((Get-Content -LiteralPath (Join-Path $testDir 'starts.txt') -Last 1) -ne $project) {throw 'project argument lost'}
    Assert-OwenTestExit $client
    'PASS: no idle watcher, six launches, direct duplicate, project, two automatic exits'
} finally {
    Set-Content -LiteralPath $stop -Value 'stop'
}
& $compiler /nologo /target:winexe /platform:x64 /codepage:65001 "/out:$PSScriptRoot\OwenSingleInstance.exe" $source
if ($LASTEXITCODE) {throw 'guard build failed'}
