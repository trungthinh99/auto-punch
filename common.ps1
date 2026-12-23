# Shared by the other scripts (dot-sourced): config and env files, DPAPI secrets, calls to
# the Telegram Bot API, and the machine's location.
# The caller sets $script:ConfigDir before resolving relative file names.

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

function Read-TelegramToken($cfg) {
  $tg = $cfg.telegram
  if (-not $tg.chatId -or -not $tg.tokenFile) { throw 'Config "telegram" thiếu chatId hoặc tokenFile.' }
  $file = Resolve-ConfigFile ([string]$tg.tokenFile)
  if (-not (Test-Path $file)) { throw "Không thấy $file. Chạy set-telegram.ps1 trước." }
  return Read-DpapiFile $file
}

# ---------------------------------------------------------------- Telegram Bot API

# One call, no retry. Errors carry Telegram's description only: the request URL holds
# the token. Exception.Data['status'] is the HTTP status, 0 when nothing answered.
function Invoke-Bot([string]$Token, [string]$Method, $Body, [int]$TimeoutSec = 60) {
  $json = '{}'
  if ($Body) { $json = $Body | ConvertTo-Json -Compress -Depth 6 }
  $params = @{
    Method          = 'Post'
    Uri             = "https://api.telegram.org/bot$Token/$Method"
    Body            = [Text.Encoding]::UTF8.GetBytes($json)
    ContentType     = 'application/json; charset=utf-8'
    TimeoutSec      = $TimeoutSec
    UseBasicParsing = $true
  }
  try { return (Invoke-WebRequest @params).Content | ConvertFrom-Json }
  catch [System.Net.WebException] {
    $detail = $_.Exception.Message
    $status = 0
    $r = $_.Exception.Response
    if ($r) {
      $status = [int]$r.StatusCode
      $detail = "HTTP $status"
      try {
        $j = (New-Object IO.StreamReader($r.GetResponseStream(), [Text.Encoding]::UTF8)).ReadToEnd() | ConvertFrom-Json
        $detail = "HTTP $status $($j.description)"
      }
      catch { }
    }
    $ex = New-Object Exception("Telegram trả lỗi khi gọi ${Method}: $detail")
    $ex.Data['status'] = $status
    throw $ex
  }
}

# Ends the command listener. Stopping its task alone is not enough: started through
# conhost.exe, the script outlives the task and would keep reading the bot's messages.
function Stop-Listener {
  Stop-ScheduledTask -TaskName 'AutoPunch-Telegram' -ErrorAction SilentlyContinue
  Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
    Where-Object { $_.CommandLine -match '-File\s+\S*telegram-bot\.ps1' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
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
