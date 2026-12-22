<#
.SYNOPSIS
  Clock in or out on the company HR site, the same way the web's punch button does.

.DESCRIPTION
  Reads /attendance/today first and only punches when the server's own data says it
  makes sense: a work day, that half of the day not on leave or a trip, no leave by
  the hour over the punch time, no leave request still waiting for approval, not
  punched yet, and inside the time window.

  Half-day leave: the normal runs (start and end of the day) skip the half that is
  off; the -HalfDay runs cover the lunch break instead: clock in at its end when the
  morning is off, clock out at its start when the afternoon is off.

  Place check: when the server does not recognise the office network, this script
  reads the machine's real position from Windows Location (the same source Chrome
  uses) and sends it, exactly like the web. Coordinates are never hard-coded: if the
  machine is not at the office, the server rejects the punch and the run fails loudly.

  Exit code: 0 = punched or skipped on purpose, 1 = failed (someone must punch by hand).

  Settings: the JSON config (-Config) holds only publishable settings (time windows,
  retries). Private values come from an env file next to it (".env", or the config's
  "envFile"): HR_BASE_URL, HR_EMAIL, HR_PASSWORD_FILE (DPAPI file from
  set-password.ps1), TELEGRAM_CHAT_ID, TELEGRAM_TOKEN_FILE. See .env.example.

  Telegram (TELEGRAM_CHAT_ID in the env file, set up by set-telegram.ps1): a
  message after every punch, every failure, and every skip that needs the person to
  act (a leave request still waiting, leave by the hour over the punch time). Quiet
  skips (holiday, already punched, the noon runs on a normal day) send nothing, and
  neither does -DryRun. A Telegram failure is logged and never changes the exit code.

.EXAMPLE
  .\punch.ps1 -Kind OUT -DryRun
  Logs in, reads today and the location, prints what it would send. Sends no punch.

.EXAMPLE
  .\punch.ps1 -Kind IN -Config .\config.test.json -IgnoreWindow
  Real punch on the TEST site, outside the normal time window.

.EXAMPLE
  .\punch.ps1 -Kind OUT -HalfDay
  The noon run: clocks out at the start of the lunch break only if the afternoon is
  on leave; skips on any other day.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidateSet('IN', 'OUT')]
  [string]$Kind,

  # Defaults to config.json next to this script (resolved below: Windows
  # PowerShell 5.1 leaves $PSScriptRoot empty inside param defaults).
  [string]$Config,

  # Do everything except the POST /attendance/punch.
  [switch]$DryRun,

  # Skip the time-window guard. For manual tests only: on the real site this can
  # record a late clock-in or an early clock-out.
  [switch]$IgnoreWindow,

  # The lunch-break run for half-day leave (IN at breakEnd, OUT at breakStart).
  # Does nothing unless that half of the day is off.
  [switch]$HalfDay
)

$ErrorActionPreference = 'Stop'
if (-not $Config) { $Config = Join-Path $PSScriptRoot 'config.json' }

# ---------------------------------------------------------------- logging

$LogDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$LogFile = Join-Path $LogDir ((Get-Date -Format 'yyyy-MM') + '.log')
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

function Write-Log([string]$Message, [string]$Level = 'INFO') {
  $line = '{0} [{1}] [{2}] {3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Kind, $Message
  Write-Host $line
  Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

# Single exit point: the result line, then the Telegram notice, then the exit code.
# $Alert marks a skip the person has to act on; ok and fail always notify.
function Finish([string]$Outcome, [string]$Message, [bool]$Alert = $false) {
  $level = 'INFO'
  if ($Outcome -eq 'fail') { $level = 'ERROR' }
  Write-Log ('KẾT QUẢ {0}: {1}' -f $Outcome.ToUpper(), $Message) $level

  $notify = $Outcome -eq 'ok' -or $Outcome -eq 'fail' -or $Alert
  if ($notify -and -not $DryRun -and $script:Cfg -and $script:Cfg.telegram) {
    try { Send-Telegram (Format-Notice $Outcome $Message) }
    catch { Write-Log "Không gửi được Telegram: $($_.Exception.Message)" 'WARN' }
  }

  if ($Outcome -eq 'fail') { exit 1 }
  exit 0
}

function Format-Minute($m) {
  if ($null -eq $m) { return '--:--' }
  $m = [int]$m
  return '{0:00}:{1:00}' -f [math]::Floor($m / 60), ($m % 60)
}

# ---------------------------------------------------------------- config + secrets

function Resolve-ConfigFile([string]$File) {
  if ([IO.Path]::IsPathRooted($File)) { return $File }
  return Join-Path $script:ConfigDir $File
}

# KEY=VALUE lines; blank lines and # comments ignored, optional quotes stripped.
function Read-EnvFile([string]$File) {
  $map = @{}
  foreach ($line in Get-Content -Path $File -Encoding UTF8) {
    $s = $line.Trim()
    if (-not $s -or $s.StartsWith('#')) { continue }
    $i = $s.IndexOf('=')
    if ($i -lt 1) { continue }
    $value = $s.Substring($i + 1).Trim()
    if ($value.Length -ge 2 -and ($value[0] -eq '"' -or $value[0] -eq "'") -and $value[-1] -eq $value[0]) {
      $value = $value.Substring(1, $value.Length - 2)
    }
    $map[$s.Substring(0, $i).Trim()] = $value
  }
  return $map
}

# Private values (site address, account, Telegram chat) live in the env file, which is
# kept out of git; the JSON config only holds settings that are safe to publish.
# Values in the env file win over the same keys written in the config.
function Merge-EnvFile($cfg) {
  $name = '.env'
  if ($cfg.envFile) { $name = [string]$cfg.envFile }
  $file = Resolve-ConfigFile $name
  if (-not (Test-Path $file)) {
    if ($cfg.envFile) { throw "Không thấy file $file (config ghi envFile). Chép từ $name.example rồi điền." }
    return
  }
  $e = Read-EnvFile $file
  $set = { param($key, $prop) if ($e[$key]) { $cfg | Add-Member -NotePropertyName $prop -NotePropertyValue $e[$key] -Force } }
  & $set 'HR_BASE_URL' 'baseUrl'
  & $set 'HR_EMAIL' 'email'
  & $set 'HR_PASSWORD' 'password'
  & $set 'HR_PASSWORD_FILE' 'passwordFile'
  if ($e['TELEGRAM_CHAT_ID']) {
    $tokenFile = 'telegram.dpapi'
    if ($e['TELEGRAM_TOKEN_FILE']) { $tokenFile = $e['TELEGRAM_TOKEN_FILE'] }
    $cfg | Add-Member -NotePropertyName telegram -NotePropertyValue ([pscustomobject]@{ chatId = [int64]$e['TELEGRAM_CHAT_ID']; tokenFile = $tokenFile }) -Force
  }
}

# DPAPI: only this Windows user on this machine can decrypt it.
function Read-DpapiFile([string]$File) {
  $sec = Get-Content -Path $File | ConvertTo-SecureString
  $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
  try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
  finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Get-Password($cfg) {
  # Plain passwords are only for the test site's published sample accounts.
  if ($cfg.password) { return [string]$cfg.password }

  if (-not $cfg.passwordFile) { throw 'Config thiếu "passwordFile".' }
  $file = Resolve-ConfigFile ([string]$cfg.passwordFile)
  if (-not (Test-Path $file)) { throw "Không thấy file mật khẩu $file. Chạy set-password.ps1 trước." }
  return Read-DpapiFile $file
}

function Enable-InsecureTls([string]$HostName) {
  # The test site serves a certificate that does not match its IP address. Only that
  # host is let through: every other call (Telegram) still checks certificates.
  if (-not ('AutoPunchTrustHost' -as [type])) {
    Add-Type @'
using System;
using System.Net;
using System.Security.Cryptography.X509Certificates;
public class AutoPunchTrustHost : ICertificatePolicy {
  public string HostName;
  public bool CheckValidationResult(ServicePoint sp, X509Certificate cert, WebRequest req, int problem) {
    return problem == 0 || string.Equals(sp.Address.Host, HostName, StringComparison.OrdinalIgnoreCase);
  }
}
'@
  }
  $policy = New-Object AutoPunchTrustHost
  $policy.HostName = $HostName
  [Net.ServicePointManager]::CertificatePolicy = $policy
}

# ---------------------------------------------------------------- Telegram

function Format-Notice([string]$Outcome, [string]$Message) {
  $what = 'vào'
  if ($Kind -eq 'OUT') { $what = 'ra' }
  if ($HalfDay) { $what += ' (nửa ngày)' }
  switch ($Outcome) {
    'ok' { $title = "✅ Đã chấm $what" }
    'fail' { $title = "❌ Chưa chấm $what được" }
    default { $title = "⚠️ Không tự chấm $what" }
  }
  if ($script:Cfg.label) { $title = "[$($script:Cfg.label)] $title" }
  $vi = [Globalization.CultureInfo]::GetCultureInfo('vi-VN')

  # A punch is two lines: the server's punch time and the day.
  if ($Outcome -eq 'ok') {
    return "$title - $($script:PunchedAt)`n" + (Get-Date).ToString('dddd dd/MM', $vi)
  }

  $lines = @($title, $Message)
  if ($Outcome -eq 'fail') { $lines += 'Script không chấm. Vào web xem và bấm tay nếu cần.' }
  $lines += ((Get-Date).ToString('dddd dd/MM HH:mm', $vi) + ' · log ' + (Split-Path $LogFile -Leaf))
  return ($lines -join "`n")
}

function Send-Telegram([string]$Text) {
  $tg = $script:Cfg.telegram
  if (-not $tg.chatId -or -not $tg.tokenFile) { throw 'Config "telegram" thiếu chatId hoặc tokenFile.' }
  $file = Resolve-ConfigFile ([string]$tg.tokenFile)
  if (-not (Test-Path $file)) { throw "Không thấy $file. Chạy set-telegram.ps1 trước." }
  $token = Read-DpapiFile $file

  $params = @{
    Method          = 'Post'
    Uri             = "https://api.telegram.org/bot$token/sendMessage"
    Body            = [Text.Encoding]::UTF8.GetBytes((@{ chat_id = $tg.chatId; text = $Text; disable_web_page_preview = $true } | ConvertTo-Json -Compress))
    ContentType     = 'application/json; charset=utf-8'
    TimeoutSec      = 15
    UseBasicParsing = $true
  }
  # Errors are logged by their message only: the request URL carries the token.
  $err = $null
  for ($i = 1; $i -le 3; $i++) {
    try {
      [void](Invoke-WebRequest @params)
      Write-Log 'Đã báo qua Telegram.'
      return
    }
    catch [System.Net.WebException] {
      $err = $_.Exception.Message
      $r = $_.Exception.Response
      if ($r) {
        $status = [int]$r.StatusCode
        try {
          $j = (New-Object IO.StreamReader($r.GetResponseStream(), [Text.Encoding]::UTF8)).ReadToEnd() | ConvertFrom-Json
          $err = "HTTP $status $($j.description)"
        }
        catch { $err = "HTTP $status" }
        # A wrong token or chat id will not fix itself.
        if ($status -lt 500 -and $status -ne 429) { break }
      }
    }
    if ($i -lt 3) { Start-Sleep -Seconds 10 }
  }
  throw $err
}

# ---------------------------------------------------------------- HTTP

function Invoke-Api([string]$Method, [string]$Path, $Body, [string]$Token) {
  $headers = @{ 'x-lang' = 'vi' }
  if ($Token) { $headers['Authorization'] = "Bearer $Token" }
  $params = @{
    Method          = $Method
    Uri             = $script:BaseUrl + $Path
    Headers         = $headers
    TimeoutSec      = 30
    UseBasicParsing = $true
  }
  if ($null -ne $Body) {
    $params.Body = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Compress))
    $params.ContentType = 'application/json; charset=utf-8'
  }

  try {
    $resp = Invoke-WebRequest @params
    return [pscustomobject]@{ Status = [int]$resp.StatusCode; Json = ($resp.Content | ConvertFrom-Json); Transient = $false; Error = $null }
  }
  catch [System.Net.WebException] {
    $r = $_.Exception.Response
    if ($null -eq $r) {
      # No HTTP response at all: DNS, timeout, Wi-Fi down.
      return [pscustomobject]@{ Status = 0; Json = $null; Transient = $true; Error = $_.Exception.Message }
    }
    $status = [int]$r.StatusCode
    $text = $null
    try { $text = (New-Object IO.StreamReader($r.GetResponseStream(), [Text.Encoding]::UTF8)).ReadToEnd() } catch { }
    if (-not $text -and $_.ErrorDetails) { $text = $_.ErrorDetails.Message }
    $json = $null
    try { $json = $text | ConvertFrom-Json } catch { }
    $msg = "HTTP $status"
    if ($json -and $json.message) { $msg = "HTTP $status $($json.code): $($json.message)" }
    return [pscustomobject]@{ Status = $status; Json = $json; Transient = ($status -ge 500 -or $status -eq 429); Error = $msg }
  }
}

# Retries only failures that may pass on their own. Never used for the punch POST:
# a lost response there may still have recorded the punch.
function Invoke-ApiRetry([string]$Method, [string]$Path, $Body, [string]$Token) {
  $res = $null
  for ($i = 1; $i -le $script:Attempts; $i++) {
    $res = Invoke-Api $Method $Path $Body $Token
    if (-not $res.Transient) { return $res }
    Write-Log ('{0} {1} lỗi tạm thời ({2}), lần {3}/{4}' -f $Method, $Path, $res.Error, $i, $script:Attempts) 'WARN'
    if ($i -lt $script:Attempts) { Start-Sleep -Seconds $script:RetryDelaySec }
  }
  return $res
}

# ---------------------------------------------------------------- location

# Mirrors the web: wait until accuracy <= 70 m, or 8 s after the first fix, and keep
# the most accurate reading. The web refuses anything coarser than 1000 m.
function Get-DeviceLocation {
  Add-Type -AssemblyName System.Device
  $w = New-Object System.Device.Location.GeoCoordinateWatcher([System.Device.Location.GeoPositionAccuracy]::High)
  try {
    [void]$w.TryStart($false, [TimeSpan]::FromSeconds(5))
    $best = $null
    $firstFix = $null
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
      if ($w.Permission -eq [System.Device.Location.GeoPositionPermission]::Denied) {
        throw 'Windows đang chặn quyền vị trí (Settings → Privacy & security → Location).'
      }
      $c = $w.Position.Location
      if (-not $c.IsUnknown) {
        if ($null -eq $firstFix) { $firstFix = Get-Date }
        if ($null -eq $best -or $c.HorizontalAccuracy -lt $best.HorizontalAccuracy) { $best = $c }
        if ($best.HorizontalAccuracy -le 70) { break }
        if (((Get-Date) - $firstFix).TotalSeconds -ge 8) { break }
      }
      Start-Sleep -Milliseconds 500
    }
    if ($null -eq $best) { throw "Không đọc được vị trí từ Windows (trạng thái: $($w.Status))." }
    return $best
  }
  finally {
    $w.Stop()
    $w.Dispose()
  }
}

# ---------------------------------------------------------------- leave requests

# Requests still waiting for approval: /attendance/today ignores them until a manager
# approves, so they are read from the person's own request list.
function Get-PendingLeave([string]$Token, [string]$Today) {
  $res = Invoke-ApiRetry 'GET' '/time-off/me' $null $Token
  if ($res.Status -ne 200) {
    Write-Log "Không đọc được đơn nghỉ chờ duyệt (/time-off/me: $($res.Error)), bỏ qua bước kiểm này." 'WARN'
    return
  }
  # ISO dates: ordinal string order is date order.
  $res.Json.requests | Where-Object {
    $_ -and $_.status -eq 'PENDING' -and
    [string]::CompareOrdinal([string]$_.start, $Today) -le 0 -and
    [string]::CompareOrdinal([string]$_.end, $Today) -ge 0
  }
}

function Format-Request($q) {
  $span = [string]$q.start
  if ($q.end -ne $q.start) { $span = "$($q.start) → $($q.end)" }
  $part = ''
  if ($q.fromTime) { $part = " $($q.fromTime)–$($q.toTime)" }
  elseif ($q.start -eq $q.end -and $q.endPart -eq 'AM') { $part = ' buổi sáng' }
  elseif ($q.start -eq $q.end -and $q.startPart -eq 'PM') { $part = ' buổi chiều' }
  return "$($q.type) $span$part"
}

# ---------------------------------------------------------------- decision

function Test-Punched($today) {
  if ($Kind -eq 'IN') { return ($null -ne $today.day.'in') }
  return ($null -ne $today.day.out)
}

# Returns @{ Action = 'punch' | 'skip' | 'fail' | 'wait'; Reason; WaitSec; Alert }.
# Alert = a skip the person must act on, so it is sent to Telegram like a failure.
function Get-Decision($t, $pending) {
  $d = $t.day
  $r = $t.rules
  $now = [int]$t.nowMin

  if ($t.exempt -or $d.exempt) { return @{ Action = 'skip'; Reason = 'Tài khoản được miễn chấm công hôm nay.' } }
  if ($d.kind -ne 'WORK') { return @{ Action = 'skip'; Reason = "Hôm nay không phải ngày làm ($($d.kind))." } }

  # TRIP counts without punching; REMOTE means not at the office this machine sits in.
  if ($t.place.away) { return @{ Action = 'skip'; Reason = "Hôm nay đăng ký $($t.place.away), không chấm từ máy văn phòng." } }

  # The server ignores a request until it is approved, so a punch now could record
  # presence on a day the person asked to be off. Leave that call to the person.
  if (@($pending).Count) {
    $list = (@($pending) | ForEach-Object { Format-Request $_ }) -join '; '
    # The start and end runs already tell; the noon runs would only repeat it.
    return @{ Action = 'skip'; Alert = (-not $HalfDay); Reason = "Có đơn nghỉ đang chờ duyệt phủ hôm nay ($list). Không tự chấm; nếu vẫn đi làm thì bấm tay." }
  }

  # A half is off only when an approved half-day leave stands behind it (leaveAm /
  # leavePm set). Once a half with leave by the hour and no punch is over, the server
  # also shows it as LEAVE, but with no leave type.
  $amOff = $d.am -eq 'TRIP' -or ($d.am -eq 'LEAVE' -and $d.leaveAm)
  $pmOff = $d.pm -eq 'TRIP' -or ($d.pm -eq 'LEAVE' -and $d.leavePm)
  if ($amOff -and $pmOff) { return @{ Action = 'skip'; Reason = "Nghỉ cả ngày (sáng $($d.am), chiều $($d.pm))." } }

  # The moment this run stands for: the normal start or end of the day, or the lunch
  # break when the other half of the day is off.
  if ($Kind -eq 'IN') {
    if ($HalfDay) {
      if (-not $amOff) { return @{ Action = 'skip'; Reason = 'Buổi sáng không nghỉ, không cần lượt vào buổi trưa.' } }
      $at = [int]$r.breakEnd
    }
    else {
      if ($amOff) { return @{ Action = 'skip'; Reason = "Buổi sáng là $($d.am); lượt nửa ngày sẽ chấm vào lúc $(Format-Minute $r.breakEnd)." } }
      $at = [int]$r.workStart
    }
  }
  else {
    if ($HalfDay) {
      if (-not $pmOff) { return @{ Action = 'skip'; Reason = 'Buổi chiều không nghỉ, không cần lượt ra buổi trưa.' } }
      $at = [int]$r.breakStart
    }
    else {
      if ($pmOff) { return @{ Action = 'skip'; Reason = "Buổi chiều là $($d.pm); lượt ra là lượt nửa ngày lúc $(Format-Minute $r.breakStart)." } }
      $at = [int]$r.workEnd
    }
  }

  if ($Kind -eq 'IN') {
    if ($null -ne $d.'in') { return @{ Action = 'skip'; Reason = "Đã chấm vào lúc $(Format-Minute $d.'in')." } }
  }
  else {
    if ($null -eq $d.'in') { return @{ Action = 'fail'; Reason = 'Hôm nay chưa có giờ vào, không chấm ra một mình. Cần xem lại.' } }
    # Never overwrite: an earlier clock-out by hand is the true leaving time.
    if ($null -ne $d.out) { return @{ Action = 'skip'; Reason = "Đã chấm ra lúc $(Format-Minute $d.out), không chấm đè." } }
  }

  # Leave by the hour over the punch moment: the person is not there at that time.
  foreach ($b in @($d.leaveByHour | Where-Object { $_ })) {
    $bFrom = [int]$b.from
    $bTo = [int]$b.to
    $span = "$(Format-Minute $bFrom)–$(Format-Minute $bTo)"
    if ($Kind -eq 'IN' -and $bFrom -le $at -and $bTo -gt $at) {
      return @{ Action = 'skip'; Alert = $true; Reason = "Nghỉ theo giờ $span phủ giờ vào $(Format-Minute $at). Không tự chấm; tới nơi thì bấm tay ""Vào làm""." }
    }
    if ($Kind -eq 'OUT' -and $bFrom -lt $at -and $bTo -ge $at) {
      return @{ Action = 'skip'; Alert = $true; Reason = "Nghỉ theo giờ $span phủ giờ ra $(Format-Minute $at). Không tự chấm; bấm tay ""Ra về"" trước khi đi." }
    }
  }

  if ($Kind -eq 'IN') {
    $from = $at - [int]$script:Cfg.inWindow.minutesBefore
    $to = $at + [int]$r.graceMinutes
  }
  else {
    $from = $at
    $after = [int]$script:Cfg.outWindow.minutesAfter
    # The noon clock-out must happen before the afternoon (which is off) begins.
    if ($HalfDay) { $after = [math]::Min($after, [int]$r.breakEnd - [int]$r.breakStart) }
    $to = $at + $after
  }

  if (-not $IgnoreWindow) {
    # The PC clock may run a little ahead of the server's: wait instead of failing.
    if ($now -lt $from -and ($from - $now) -le 5) {
      return @{ Action = 'wait'; WaitSec = (($from - $now) * 60 + 5); Reason = "Giờ server $(Format-Minute $now), chờ tới $(Format-Minute $from)." }
    }
    if ($now -lt $from -or $now -gt $to) {
      return @{ Action = 'fail'; Reason = "Ngoài khung giờ $(Format-Minute $from)–$(Format-Minute $to) (giờ server $(Format-Minute $now)), không tự chấm." }
    }
  }
  return @{ Action = 'punch'; Reason = "Giờ server $(Format-Minute $now)." }
}

# ---------------------------------------------------------------- main

try {
  $configPath = (Resolve-Path $Config).Path
  $script:ConfigDir = Split-Path $configPath
  $script:Cfg = Get-Content -Raw -Encoding UTF8 -Path $configPath | ConvertFrom-Json
  Merge-EnvFile $script:Cfg
  if (-not $Cfg.baseUrl -or -not $Cfg.email) { throw 'Thiếu HR_BASE_URL hoặc HR_EMAIL (file .env cạnh config).' }
  $script:BaseUrl = ([string]$Cfg.baseUrl).TrimEnd('/')
  $script:Attempts = 4
  $script:RetryDelaySec = 45
  if ($Cfg.retry) {
    $script:Attempts = [int]$Cfg.retry.attempts
    $script:RetryDelaySec = [int]$Cfg.retry.delaySec
  }

  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  if ($Cfg.insecureTls) { Enable-InsecureTls ([Uri]$BaseUrl).Host }

  $mode = ''
  if ($DryRun) { $mode += ' [dry run]' }
  if ($IgnoreWindow) { $mode += ' [bỏ qua khung giờ]' }
  if ($HalfDay) { $mode += ' [nửa ngày]' }
  Write-Log "Bắt đầu${mode}: $($Cfg.email) @ $BaseUrl"

  $password = Get-Password $Cfg
  $login = Invoke-ApiRetry 'POST' '/auth/login' @{ email = $Cfg.email; password = $password; rememberMe = $false } $null
  $password = $null
  if ($login.Status -ne 200) { Finish 'fail' "Đăng nhập lỗi: $($login.Error)" }
  $token = $login.Json.tokens.accessToken

  $pending = $null
  while ($true) {
    $res = Invoke-ApiRetry 'GET' '/attendance/today' $null $token
    if ($res.Status -ne 200) { Finish 'fail' "Không đọc được /attendance/today: $($res.Error)" }
    $t = $res.Json
    $line = 'Hôm nay {0}: {1}, sáng {2}, chiều {3}, vào {4}, ra {5}, giờ làm {6}–{7}' -f `
      $t.today, $t.day.kind, $t.day.am, $t.day.pm, (Format-Minute $t.day.'in'), (Format-Minute $t.day.out), `
      (Format-Minute $t.rules.workStart), (Format-Minute $t.rules.workEnd)
    $hourly = @($t.day.leaveByHour | Where-Object { $_ } | ForEach-Object { '{0}–{1}' -f (Format-Minute $_.from), (Format-Minute $_.to) }) -join ', '
    if ($hourly) { $line += ", nghỉ theo giờ $hourly" }
    Write-Log $line

    # Read once: a request does not change while this run waits a few minutes.
    if ($null -eq $pending) { $pending = @(Get-PendingLeave $token ([string]$t.today)) }

    $decision = Get-Decision $t $pending
    if ($decision.Action -ne 'wait') { break }
    Write-Log $decision.Reason
    Start-Sleep -Seconds $decision.WaitSec
  }
  if ($decision.Action -ne 'punch') { Finish $decision.Action $decision.Reason ([bool]$decision.Alert) }
  Write-Log "Sẽ chấm. $($decision.Reason)"

  # Same branching as the web's punch handler.
  $body = @{ kind = $Kind }
  $p = $t.place
  if ($p.network) {
    Write-Log 'Server nhận ra mạng công ty, không cần vị trí.'
  }
  elseif ($p.open) {
    Write-Log 'Site không giới hạn nơi chấm, không cần vị trí.'
  }
  else {
    $loc = Get-DeviceLocation
    $acc = [math]::Round($loc.HorizontalAccuracy)
    $near = $null
    foreach ($s in @($p.sites | Where-Object { $_ })) {
      $dist = $loc.GetDistanceTo((New-Object System.Device.Location.GeoCoordinate([double]$s.lat, [double]$s.lng)))
      if ($null -eq $near -or $dist -lt $near.Dist) { $near = @{ Name = $s.name; Dist = [math]::Round($dist); Radius = $s.radius } }
    }
    $where = 'không có văn phòng nào để so'
    if ($near) { $where = "cách $($near.Name) $($near.Dist) m (bán kính $($near.Radius) m)" }
    Write-Log "Server không nhận ra mạng công ty, dùng vị trí thật của máy: $where, sai số ±$acc m."
    if ($loc.HorizontalAccuracy -gt 1000) { Finish 'fail' "Vị trí quá thô (±$acc m), web cũng sẽ từ chối." }
    $body = @{ kind = $Kind; lat = $loc.Latitude; lng = $loc.Longitude; accuracy = $loc.HorizontalAccuracy }
  }

  if ($DryRun) { Finish 'dry' "Sẽ gửi POST /attendance/punch $($body | ConvertTo-Json -Compress)" }

  $after = $null
  for ($i = 1; $i -le $Attempts; $i++) {
    $res = Invoke-Api 'POST' '/attendance/punch' $body $token
    if ($res.Status -eq 200) { $after = $res.Json; break }
    if (-not $res.Transient) { Finish 'fail' "Server từ chối lượt chấm: $($res.Error)" }
    Write-Log "POST /attendance/punch lỗi tạm thời ($($res.Error)), lần $i/$Attempts" 'WARN'
    if ($i -lt $Attempts) { Start-Sleep -Seconds $RetryDelaySec }

    # The punch may have landed even though the response was lost: check before resending.
    $chk = Invoke-Api 'GET' '/attendance/today' $null $token
    if ($chk.Status -eq 200 -and (Test-Punched $chk.Json)) { $after = $chk.Json; break }
  }
  if ($null -eq $after) { Finish 'fail' 'Không gửi được lượt chấm sau nhiều lần thử.' }

  # Trust the server's day record, not the punch list: a clock-out in the same
  # minute as the clock-in is listed but not counted.
  if (-not (Test-Punched $after)) { Finish 'fail' "Server trả 200 nhưng ngày công chưa ghi giờ $Kind." }
  $last = @($after.punches | Where-Object { $_.kind -eq $Kind }) | Select-Object -Last 1
  $at = $after.day.out
  if ($Kind -eq 'IN') { $at = $after.day.'in' }
  $script:PunchedAt = Format-Minute $at
  Finish 'ok' "Đã chấm $Kind lúc $(Format-Minute $at) (method $($last.method))."
}
catch {
  Finish 'fail' "Lỗi không lường trước: $($_.Exception.Message)"
}
