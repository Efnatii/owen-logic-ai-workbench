param([ValidateSet('Install','Upgrade','Remove','Status')][string]$Action='Status')
$ErrorActionPreference='Stop'
$dir=Join-Path $env:LOCALAPPDATA 'Programs\OwenSingleInstance'
$app=Join-Path $dir 'OwenSingleInstance.exe'
$editor=Join-Path $env:LOCALAPPDATA 'Programs\Owen\Owen Logic\ProgramRelayFBD.exe'
$status=Join-Path $dir 'status.txt'
$mode=Join-Path $dir 'on-demand.v1'
$source=Join-Path $PSScriptRoot 'OwenSingleInstance.exe'
$backup=Join-Path $dir 'original'
$startup=Join-Path ([Environment]::GetFolderPath('Startup')) 'OwenSingleInstance.lnk'
$links=@(
    (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Owen Logic.lnk'),
    (Join-Path ([Environment]::GetFolderPath('Programs')) 'Owen\Owen Logic\Owen Logic.lnk')
)
$key='HKCU:\Software\Classes\OwenLogic.Document2\shell\open\command'
$originalCommand='"'+$editor+'" "%1"'
$guardCommand='"'+$app+'" "%1"'
$shell=New-Object -ComObject WScript.Shell
function Show-OwenGuard {
    "On-demand integration: $(Test-Path -LiteralPath $mode)"
    if (Test-Path -LiteralPath $status) { Get-Content -LiteralPath $status }
    Get-Process -Name OwenSingleInstance,ProgramRelayFBD -ErrorAction SilentlyContinue | Select-Object Name,Id,Path
    foreach($link in $links + @($startup)) {
        if(Test-Path -LiteralPath $link) {
            $s=$shell.CreateShortcut($link)
            Write-Output "$link -> $($s.TargetPath) $($s.Arguments)"
        }
    }
    (Get-Item -LiteralPath $key).GetValue('')
}
function Restore-OwenLinks {
    if ((Get-Item -LiteralPath $key).GetValue('') -eq $guardCommand) {
        Set-Item -LiteralPath $key -Value $originalCommand
    }
    for ($i=0; $i -lt $links.Count; $i++) {
        $file=$links[$i]
        if ((Test-Path -LiteralPath $file) -and $shell.CreateShortcut($file).TargetPath -eq $app) {
            Copy-Item -LiteralPath (Join-Path $backup "$i.lnk") -Destination $file -Force
        }
    }
    if ((Test-Path -LiteralPath $startup) -and $shell.CreateShortcut($startup).TargetPath -eq $app) {
        Remove-Item -LiteralPath $startup
    }
}
if ($Action -ne 'Status') {
    if (Get-Process -Name ProgramRelayFBD,OwenSingleInstance -ErrorAction SilentlyContinue) {
        throw 'Close the editor normally and exit any old tray helper before setup.'
    }
    if ($Action -ne 'Remove' -and !(Test-Path -LiteralPath $source -PathType Leaf)) {throw 'Build first'}
}
if ($Action -eq 'Remove') {
    Restore-OwenLinks
    if (Test-Path -LiteralPath $mode) {Remove-Item -LiteralPath $mode}
    Write-Output 'Original launch paths restored. No helper is running.'
} elseif ($Action -eq 'Upgrade') {
    if (!(Test-Path -LiteralPath $app -PathType Leaf) -or $source -eq $app) {throw 'Upgrade from the build directory'}
    if ((Get-Item -LiteralPath $key).GetValue('') -ne $guardCommand) {throw 'Unexpected file association'}
    for ($i=0; $i -lt $links.Count; $i++) {
        $s=$shell.CreateShortcut($links[$i])
        if ($s.TargetPath -ne $app -or $s.Arguments -or !(Test-Path -LiteralPath (Join-Path $backup "$i.lnk"))) {throw 'Unexpected shortcut or missing backup'}
    }
    $hasStartup=Test-Path -LiteralPath $startup
    if ($hasStartup) {
        $old=$shell.CreateShortcut($startup)
        if ($old.TargetPath -ne $app -or $old.Arguments -ne '--watch') {throw 'Unrelated startup shortcut, cancelled'}
    }
    $save=Join-Path $dir ('previous-'+[guid]::NewGuid().ToString('N').Substring(0,8))
    $null=New-Item -ItemType Directory -Path $save
    $setup=Join-Path $dir 'Setup.ps1'
    $hadMode=Test-Path -LiteralPath $mode
    Copy-Item -LiteralPath $app,$setup -Destination $save
    if ($hasStartup) {Copy-Item -LiteralPath $startup -Destination $save}
    try {
        Copy-Item -LiteralPath $source -Destination $app -Force
        Copy-Item -LiteralPath $PSCommandPath -Destination $setup -Force
        if ((Get-FileHash -LiteralPath $source).Hash -ne (Get-FileHash -LiteralPath $app).Hash) {throw 'Build mismatch'}
        if ($hasStartup) {Remove-Item -LiteralPath $startup}
        if (Test-Path -LiteralPath $startup) {throw 'Old startup entry remains'}
        if (!$hadMode) {Set-Content -LiteralPath $mode -Value '1' -Encoding ascii}
    } catch {
        Copy-Item -LiteralPath (Join-Path $save 'OwenSingleInstance.exe') -Destination $app -Force
        Copy-Item -LiteralPath (Join-Path $save 'Setup.ps1') -Destination $setup -Force
        if ($hasStartup) {Copy-Item -LiteralPath (Join-Path $save 'OwenSingleInstance.lnk') -Destination $startup -Force}
        if (!$hadMode -and (Test-Path -LiteralPath $mode)) {Remove-Item -LiteralPath $mode}
        throw
    }
    "Previous files saved in $save"
} elseif ($Action -eq 'Install') {
    if (!(Test-Path -LiteralPath $editor -PathType Leaf)) {throw 'Expected editor installation missing'}
    if ((Test-Path -LiteralPath $startup) -or (Test-Path -LiteralPath $app)) {throw 'Guard already installed or path in use'}
    if ((Get-Item -LiteralPath $key).GetValue('') -ne $originalCommand) {throw 'Unexpected file association'}
    foreach ($file in $links) {
        $s=$shell.CreateShortcut($file)
        if ($s.TargetPath -ne $editor -or $s.Arguments) {throw "Unexpected shortcut: $file"}
    }
    $null=New-Item -ItemType Directory -Path $backup -Force
    for ($i=0; $i -lt $links.Count; $i++) {
        Copy-Item -LiteralPath $links[$i] -Destination (Join-Path $backup "$i.lnk")
    }
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'OwenSingleInstance.exe') -Destination $app
    Copy-Item -LiteralPath $PSCommandPath -Destination (Join-Path $dir 'Setup.ps1')
    try {
        foreach($file in $links) {
            $s=$shell.CreateShortcut($file)
            $s.TargetPath=$app
            $s.IconLocation=$editor+',0'
            $s.Save()
        }
        Set-Item -LiteralPath $key -Value $guardCommand
        foreach($file in $links) {
            if ($shell.CreateShortcut($file).TargetPath -ne $app) {throw "Shortcut failed: $file"}
        }
        if ((Get-Item -LiteralPath $key).GetValue('') -ne $guardCommand) {throw 'Association failed'}
        Set-Content -LiteralPath $mode -Value '1' -Encoding ascii
    } catch {Restore-OwenLinks; throw}
}
Show-OwenGuard
