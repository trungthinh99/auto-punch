<#
.SYNOPSIS
  Let every AutoPunch task run while nobody is signed in to Windows (after a power cut,
  the machine can stay at the lock screen).

.DESCRIPTION
  Asks for administrator rights and for this Windows account's password (the password,
  not the PIN). Task Scheduler keeps it encrypted; this script never writes it anywhere.
  Run it again after changing the Windows password.

  1. Runs a trial task in the new mode: punch.ps1 -DryRun (secrets, network, HR site) and
     Windows Location. If anything fails, nothing is changed.
  2. Switches the AutoPunch-* tasks to the new mode and makes the Telegram listener start
     with Windows. If a switch fails, every task is put back as it was.
  3. Leaves AutoPunch-BootCheck, which repeats the trial at the next start of Windows,
     before anyone signs in. It removes itself after a day.

  Log: logs\run-mode.log. Previous task definitions: logs\tasks-backup\*.xml.
#>
param(
  # Used by the trial tasks: run the checks and write the result to this file.
  [string]$Probe,
  # Used when the script restarts itself as administrator: who asked.
  [string]$ForUser
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
$self = Join-Path $PSScriptRoot 'set-run-mode.ps1'
$punch = Join-Path $PSScriptRoot 'punch.ps1'
$logDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$log = Join-Path $logDir 'run-mode.log'
$user = "$env:USERDOMAIN\$env:USERNAME"
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

function Write-Log([string]$Message) {
  Write-Host $Message
  Add-Content -Path $log -Value ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8
}

# ---------------------------------------------------------------- the trial itself

if ($Probe) {
  $signedIn = [bool](Get-Process explorer -ErrorAction SilentlyContinue)
  $r = @("phiên $([Diagnostics.Process]::GetCurrentProcess().SessionId), có người đăng nhập: $signedIn")
  $shell = Join-Path $PSHOME 'powershell.exe'
  # At start-up the Wi-Fi may need a moment; punch.ps1 retries by itself.
  & $shell -NoProfile -ExecutionPolicy Bypass -File $punch -Kind OUT -DryRun -IgnoreWindow | Out-Null
  if ($LASTEXITCODE -eq 0) { $r += 'punch=OK' } else { $r += "punch=LỖI, mã thoát $LASTEXITCODE (xem log chấm công)" }
  try { $r += "location=OK, sai số $([math]::Round((Get-DeviceLocation).HorizontalAccuracy)) m" }
  catch { $r += "location=LỖI, $($_.Exception.Message)" }
  Write-Log ('Thử không cần đăng nhập: ' + ($r -join '; '))
  # Written whole, then renamed: the waiting side never reads half a file.
  $r | Set-Content -Path "$Probe.tmp" -Encoding UTF8
  Move-Item "$Probe.tmp" $Probe -Force
  exit 0
}

# ---------------------------------------------------------------- administrator rights

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
  Write-Host 'Windows sẽ hỏi quyền quản trị, bấm Yes. Phần còn lại ở cửa sổ mới.'
  Start-Process powershell.exe -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$self`" -ForUser `"$user`""
  exit 0
}

# ---------------------------------------------------------------- helpers

function Read-WindowsPassword {
  Add-Type -AssemblyName System.DirectoryServices.AccountManagement
  $kind = [DirectoryServices.AccountManagement.ContextType]::Machine
  if ($env:USERDOMAIN -ne $env:COMPUTERNAME) { $kind = [DirectoryServices.AccountManagement.ContextType]::Domain }
  $ctx = New-Object DirectoryServices.AccountManagement.PrincipalContext($kind)
  for ($i = 1; $i -le 3; $i++) {
    $sec = Read-Host "Mật khẩu Windows của $user (không phải mã PIN)" -AsSecureString
    $plain = (New-Object Net.NetworkCredential('', $sec)).Password
    if ($plain -and $ctx.ValidateCredentials($env:USERNAME, $plain)) { return $plain }
    Write-Host 'Mật khẩu chưa đúng.' -ForegroundColor Yellow
  }
  throw 'Sai mật khẩu 3 lần, chưa đổi gì.'
}

function New-PowerShellAction([string]$Arguments) {
  return New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File $Arguments" -WorkingDirectory $PSScriptRoot
}

function Invoke-Trial([string]$Password) {
  $name = 'AutoPunch-Test-RunMode'
  $file = Join-Path $logDir 'run-mode-probe.txt'
  Remove-Item $file -ErrorAction SilentlyContinue
  try {
    [void](Register-ScheduledTask -TaskName $name -Action (New-PowerShellAction "`"$self`" -Probe `"$file`"") -User $user -Password $Password -RunLevel Limited -Force)
    Start-ScheduledTask -TaskName $name
    for ($i = 0; $i -lt 90 -and -not (Test-Path $file); $i++) { Start-Sleep -Seconds 1 }
    if (-not (Test-Path $file)) { throw "Task thử không trả kết quả (mã $((Get-ScheduledTaskInfo -TaskName $name).LastTaskResult))." }
    return @(Get-Content -Path $file -Encoding UTF8)
  }
  finally {
    Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction SilentlyContinue
    Remove-Item $file -ErrorAction SilentlyContinue
  }
}

function Switch-Tasks([string]$Password) {
  $backupDir = Join-Path $logDir 'tasks-backup'
  New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
  $old = [ordered]@{}
  foreach ($t in Get-ScheduledTask -TaskPath '\' | Where-Object { $_.TaskName -in 'AutoPunch-IN', 'AutoPunch-OUT', 'AutoPunch-IN-HalfDay', 'AutoPunch-OUT-HalfDay', 'AutoPunch-Telegram' }) {
    $old[$t.TaskName] = Export-ScheduledTask -TaskName $t.TaskName
    [IO.File]::WriteAllText((Join-Path $backupDir "$($t.TaskName).xml"), $old[$t.TaskName], [Text.Encoding]::Unicode)
  }
  if (-not $old.Count) { throw 'Không thấy task AutoPunch nào.' }

  Stop-Listener
  try {
    foreach ($name in $old.Keys) {
      $xml = [xml]$old[$name]
      $xml.Task.Principals.Principal.LogonType = 'Password'
      if ($name -eq 'AutoPunch-Telegram') {
        # No session, so no window to hide any more; and do not wait for the 5-minute tick.
        $ns = $xml.Task.NamespaceURI
        $xml.Task.Actions.Exec.Command = 'powershell.exe'
        $xml.Task.Actions.Exec.Arguments = ([string]$xml.Task.Actions.Exec.Arguments) -replace '^--headless\s+powershell\.exe\s+', ''
        $triggers = $xml.DocumentElement.GetElementsByTagName('Triggers', $ns)[0]
        if (-not $triggers.GetElementsByTagName('BootTrigger', $ns).Count) {
          $boot = $xml.CreateElement('BootTrigger', $ns)
          $enabled = $xml.CreateElement('Enabled', $ns)
          $enabled.InnerText = 'true'
          [void]$boot.AppendChild($enabled)
          [void]$triggers.AppendChild($boot)
        }
      }
      [void](Register-ScheduledTask -TaskName $name -Xml $xml.OuterXml -User $user -Password $Password -Force)
      $mode = [string](Get-ScheduledTask -TaskName $name).Principal.LogonType
      if ($mode -ne 'Password') { throw "$name vẫn ở chế độ $mode." }
      Write-Log "Đã chuyển $name."
    }
  }
  catch {
    $why = $_.Exception.Message
    foreach ($name in $old.Keys) {
      # A task that already needed the password still needs it when it is put back.
      $back = @{ TaskName = $name; Xml = $old[$name]; Force = $true }
      if ($old[$name] -match '<LogonType>Password</LogonType>') { $back.User = $user; $back.Password = $Password }
      [void](Register-ScheduledTask @back)
    }
    Start-ScheduledTask -TaskName 'AutoPunch-Telegram' -ErrorAction SilentlyContinue
    throw "$why Đã trả mọi task về như cũ."
  }
  Start-ScheduledTask -TaskName 'AutoPunch-Telegram'
}

function Register-BootCheck([string]$Password) {
  $trigger = New-ScheduledTaskTrigger -AtStartup
  $trigger.EndBoundary = (Get-Date).AddDays(1).ToString('s')
  $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 15) -DeleteExpiredTaskAfter (New-TimeSpan -Seconds 0)
  $file = Join-Path $logDir 'boot-check.txt'
  Remove-Item $file -ErrorAction SilentlyContinue
  [void](Register-ScheduledTask -TaskName 'AutoPunch-BootCheck' -Action (New-PowerShellAction "`"$self`" -Probe `"$file`"") -Trigger $trigger -Settings $settings -User $user -Password $Password -RunLevel Limited -Force)
}

# ---------------------------------------------------------------- main

try {
  if ($ForUser -and $ForUser -ne $user) { throw "Cửa sổ này đang chạy bằng $user, không phải $ForUser. Bí mật chỉ mở được bằng $ForUser." }
  $password = Read-WindowsPassword
  Write-Log 'Mật khẩu đúng. Đang chạy thử ở chế độ không cần đăng nhập, khoảng 30 giây...'
  $result = Invoke-Trial $password
  if ($result -notcontains 'punch=OK') { throw 'Chạy thử không đạt, chưa đổi gì.' }
  if (-not ($result -like 'location=OK*')) { throw 'Chấm được nhưng không đọc được vị trí ở chế độ này, chưa đổi gì.' }
  Switch-Tasks $password
  Register-BootCheck $password
  Write-Log 'XONG. Khởi động lại máy, để yên ở màn hình khoá khoảng 2 phút rồi gửi /vao cho bot để thử.'
}
catch { Write-Log "LỖI: $($_.Exception.Message)" }
finally { $password = $null }
[void](Read-Host 'Nhấn Enter để đóng cửa sổ này')
