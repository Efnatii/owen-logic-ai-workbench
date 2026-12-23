# Windows PowerShell 5.1. Observe the editor only; never send input or open COM.
param([int]$EditorId, [long]$Main, [int]$WaitSeconds=20, [switch]$WatchLink, [string]$ExpectedPort, [string]$ExpectedModel)
$ProgressPreference='SilentlyContinue';$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
Add-Type -AssemblyName System.Drawing,System.Runtime.WindowsRuntime,UIAutomationClient,UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class ReadOnlyView {
 [DllImport("kernel32.dll",CharSet=CharSet.Unicode)] public static extern uint QueryDosDevice(string name,System.Text.StringBuilder path,int count);
 [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hwnd,out uint pid);
 [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr hwnd,IntPtr dc,uint flags);
 [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hwnd,uint how);
}
'@
$null=[Windows.Media.Ocr.OcrEngine,Windows.Foundation,ContentType=WindowsRuntime]
$null=[Windows.Graphics.Imaging.BitmapDecoder,Windows.Graphics.Imaging,ContentType=WindowsRuntime]
$null=[Windows.Storage.Streams.IRandomAccessStream,Windows.Storage.Streams,ContentType=WindowsRuntime]
$asTask=[System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.IsGenericMethod -and $_.GetParameters().Count -eq 1 -and $_.GetGenericArguments().Count -eq 1 }|Select-Object -First 1
function Read-Async($op,$type){
 $task=$asTask.MakeGenericMethod($type).Invoke($null,@($op))
 if(!$task.Wait(3000)){throw 'OCR timeout'}
 $task.Result
}
$ocr=[Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage([Windows.Globalization.Language,Windows.Globalization,ContentType=WindowsRuntime]::new('ru'))
$en=[Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage([Windows.Globalization.Language,Windows.Globalization,ContentType=WindowsRuntime]::new('en-US'))
if(!$ocr -or !$en){throw 'Windows Russian and English OCR required'}
function Read-Label($label,$engine,$scale) {
 $rect=$label.Current.BoundingRectangle
 if($rect.Width -lt 1 -or $rect.Height -lt 1 -or $rect.Width -gt 1400 -or $rect.Height -gt 1500){throw 'Label size'}
 $img=[Drawing.Bitmap]::new([int]$rect.Width,[int]$rect.Height)
 $g=[Drawing.Graphics]::FromImage($img)
 $dc=$g.GetHdc()
 try {if(![ReadOnlyView]::PrintWindow([IntPtr]$label.Current.NativeWindowHandle,$dc,1)){throw 'Cannot read label'}}
 finally {$g.ReleaseHdc($dc);$g.Dispose()}
 $big=[Drawing.Bitmap]::new($img,$scale*$img.Width,$scale*$img.Height)
 $mem=[IO.MemoryStream]::new()
 try {
  $big.Save($mem,[Drawing.Imaging.ImageFormat]::Png)
  $mem.Position=0
  $stream=[IO.WindowsRuntimeStreamExtensions]::AsRandomAccessStream($mem)
  $decoder=Read-Async ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
  $soft=Read-Async ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
  $res=Read-Async ($engine.RecognizeAsync($soft)) ([Windows.Media.Ocr.OcrResult])
  $res.Lines|ForEach-Object {$_.Text}
 } finally {$mem.Dispose();$img.Dispose();$big.Dispose();if($soft){$soft.Dispose()}}
}
$ae=[Windows.Automation.AutomationElement]
function Find-View($root,$property,$value){
 $root.FindFirst([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.PropertyCondition]::new($property,$value))
}
function Get-Identity {
 $apps=@(Get-Process -Name ProgramRelayFBD)
 [uint32]$owner=0
 $null=[ReadOnlyView]::GetWindowThreadProcessId([IntPtr]$Main,[ref]$owner)
 if($apps.Count -ne 1 -or $apps[0].Id -ne $EditorId -or $owner -ne $EditorId){throw 'Editor changed'}
 $apps[0].StartTime.Ticks
}
$started=Get-Identity
$root=$ae::FromHandle([IntPtr]$Main)
function Read-Port {
 $strip=$root
 if(!$strip){throw 'Status bar unavailable'}
 $ports=@($strip.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.PropertyCondition]::new($ae::ControlTypeProperty,[Windows.Automation.ControlType]::Button))|ForEach-Object {$_.Current.Name}|Where-Object {$_ -match '^COM[0-9]+$'})
 if($ports.Count -ne 1){throw 'Port unavailable'}
 $ports[0]
}
$port=Read-Port
function Get-Info {
 $info=$root.FindFirst([Windows.Automation.TreeScope]::Children,[Windows.Automation.PropertyCondition]::new($ae::NameProperty,'Информация'))
 if($info -and ($info.Current.ProcessId -ne $EditorId -or [ReadOnlyView]::GetWindow([IntPtr]$info.Current.NativeWindowHandle,4).ToInt64() -ne $Main)){throw 'Unexpected owner'}
 $info
}
function Read-DevicePath {
 $buf=[Text.StringBuilder]::new(1024)
 if(![ReadOnlyView]::QueryDosDevice($port,$buf,$buf.Capacity)){throw 'Port disappeared'}
 $buf.ToString()
}
function Test-Continuity {
 if(!$tracking){return}
 if((Get-Identity) -ne $started -or $root.Current.Name -ne $title -or
    $portControl.Current.Name -ne $port -or $modelControl.Current.Name -ne $ExpectedModel -or
    (Read-DevicePath) -ne $devicePath){throw 'Editor, model or port changed'}
 $now=$watch.ElapsedMilliseconds
 if($samples.Count -gt 0 -and $now-$samples[$samples.Count-1] -gt 750){throw 'Observation stalled'}
 $samples.Add($now)
}
function Get-FreshReport {
 $ru=$null
 $digits=$null
if(Get-Info){throw 'Close the previous Information dialog before this check'}
$timer=[Diagnostics.Stopwatch]::StartNew()
$info=$null
while($timer.Elapsed.TotalSeconds -lt $WaitSeconds){
 Test-Continuity
 if((Get-Identity) -ne $started){throw 'Process changed'}
 $info=Get-Info
 if($info){break}
 Start-Sleep -Milliseconds 75
}
if(!$info){throw 'No new Information dialog'}
$handle=$info.Current.NativeWindowHandle
$group=Find-View $info $ae::NameProperty 'Информация о подключенном приборе'
if(!$group){throw 'No connected-device section'}
$seen=$false
$timer.Restart()
while($timer.Elapsed.TotalSeconds -lt 12){
 Test-Continuity
 if((Get-Identity) -ne $started){throw 'Editor changed'}
 $label=Find-View $group $ae::NameProperty 'nRichTextLabel1'
 if($label -and $label.Current.BoundingRectangle.Height -gt 0){
  if(!$seen){
   $startLines=@(Read-Label $label $ocr 3)
   if(($startLines -join ' ') -notmatch 'Обнаружение\s+устройств'){throw 'Discovery phase not observed'}
   $seen=$true
  } elseif($label.Current.BoundingRectangle.Height -ge 60){
   $ru=@(Read-Label $label $ocr 3)
   $digits=@(Read-Label $label $en 4)
   if(($ru -join ' ') -match 'Головное\s+устройство'){break}
  }
 }
 Start-Sleep -Milliseconds 100
}
if(!$ru -or !$digits){throw 'No completed device report'}
if((Get-Identity) -ne $started -or (Read-Port) -ne $port -or (Get-Info).Current.NativeWindowHandle -ne $handle){throw 'Target changed'}
[pscustomobject]@{port=$port;dialog=$handle;discovery=$seen;ru=$ru;digits=$digits}
}
if(!$WatchLink){
 Get-FreshReport|ConvertTo-Json -Compress
 return
}
if($port -ne $ExpectedPort){throw 'Wrong COM port'}
$buttons=$root.FindAll([Windows.Automation.TreeScope]::Descendants,[Windows.Automation.PropertyCondition]::new($ae::ControlTypeProperty,[Windows.Automation.ControlType]::Button))
$portMatches=@($buttons|Where-Object {$_.Current.Name -eq $port})
$modelMatches=@($buttons|Where-Object {$_.Current.Name -eq $ExpectedModel})
if($portMatches.Count -ne 1 -or $modelMatches.Count -ne 1){throw 'No matching device status'}
$portControl=$portMatches[0]
$modelControl=$modelMatches[0]
$parent=[Windows.Automation.TreeWalker]::RawViewWalker
if($parent.GetParent($portControl).Current.NativeWindowHandle -ne $parent.GetParent($modelControl).Current.NativeWindowHandle){throw 'Status bar mismatch'}
$title=$root.Current.Name
$devicePath=Read-DevicePath
$first=Get-FreshReport
$watch=[Diagnostics.Stopwatch]::StartNew()
$samples=[Collections.Generic.List[long]]::new()
$tracking=$true
Test-Continuity
while((Get-Info) -or $watch.ElapsedMilliseconds -lt 5000){
 Test-Continuity
 if($watch.Elapsed.TotalSeconds -gt $WaitSeconds){throw 'Close the first report to continue'}
 Start-Sleep -Milliseconds 85
}
$second=Get-FreshReport
Test-Continuity
[pscustomobject]@{first=$first;second=$second;samples=$samples.ToArray()}|ConvertTo-Json -Depth 5 -Compress
