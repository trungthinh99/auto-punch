<#
.SYNOPSIS
  Connect punch.ps1 to a Telegram bot: save the bot token (DPAPI) and the chat id.

.DESCRIPTION
  Before running:
    1. In Telegram, open @BotFather, send /newbot, and copy the token it gives.
    2. Open the new bot and press Start (or send it any message).
  Then run this script and paste the token. It checks the token, finds the chat that
  wrote to the bot, asks to confirm it, saves the token encrypted for this Windows
  user only, writes TELEGRAM_CHAT_ID / TELEGRAM_TOKEN_FILE into the config's env file
  (.env by default, git-ignored), and sends a test message. Run it again to change the
  bot or the chat.
#>
param([string]$Config)

$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 leaves $PSScriptRoot empty inside param defaults.
if (-not $Config) { $Config = Join-Path $PSScriptRoot 'config.json' }
$configPath = (Resolve-Path $Config).Path
$configDir = Split-Path $configPath
$envName = [string](Get-Content -Raw -Encoding UTF8 $configPath | ConvertFrom-Json).envFile
if (-not $envName) { $envName = '.env' }
$envPath = $envName
if (-not [IO.Path]::IsPathRooted($envPath)) { $envPath = Join-Path $configDir $envPath }
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

# Errors carry Telegram's description only: the request URL holds the token.
function Invoke-Bot([string]$Token, [string]$Method, $Body) {
  $json = '{}'
  if ($Body) { $json = $Body | ConvertTo-Json -Compress }
  $params = @{
    Method          = 'Post'
    Uri             = "https://api.telegram.org/bot$Token/$Method"
    Body            = [Text.Encoding]::UTF8.GetBytes($json)
    ContentType     = 'application/json; charset=utf-8'
    TimeoutSec      = 60
    UseBasicParsing = $true
  }
  try { return (Invoke-WebRequest @params).Content | ConvertFrom-Json }
  catch [System.Net.WebException] {
    $detail = $_.Exception.Message
    $r = $_.Exception.Response
    if ($r) {
      try {
        $j = (New-Object IO.StreamReader($r.GetResponseStream(), [Text.Encoding]::UTF8)).ReadToEnd() | ConvertFrom-Json
        $detail = "$($j.error_code) $($j.description)"
      }
      catch { }
    }
    throw "Telegram trả lỗi khi gọi ${Method}: $detail"
  }
}

try {
  $sec = Read-Host 'Dán bot token lấy từ @BotFather' -AsSecureString
  $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
  try { $token = ([Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)).Trim() }
  finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
  if ($token -notmatch '^\d+:[A-Za-z0-9_-]+$') { throw 'Token không đúng dạng "123456789:AAH...". Chép lại từ @BotFather.' }

  $me = (Invoke-Bot $token 'getMe' $null).result
  Write-Host "Token đúng. Bot: @$($me.username) ($($me.first_name))"

  # The chat to send to: the latest private message anyone sent the bot.
  $chat = $null
  $offset = 0
  $asked = $false
  $deadline = (Get-Date).AddMinutes(3)
  while (-not $chat -and (Get-Date) -lt $deadline) {
    $updates = Invoke-Bot $token 'getUpdates' @{ offset = $offset; timeout = 25 }
    foreach ($u in @($updates.result | Where-Object { $_ })) {
      $offset = [int64]$u.update_id + 1
      if ($u.message -and $u.message.chat.type -eq 'private') { $chat = $u.message.chat }
    }
    if (-not $chat -and -not $asked) {
      Write-Host "Chưa thấy tin nào. Mở Telegram, vào @$($me.username), bấm Start (hoặc gửi một tin bất kỳ). Đang chờ, tối đa 3 phút..."
      $asked = $true
    }
  }
  if (-not $chat) { throw "Không thấy tin nào gửi cho @$($me.username). Bấm Start trong chat với bot rồi chạy lại." }

  $who = (@($chat.first_name, $chat.last_name) | Where-Object { $_ }) -join ' '
  if ($chat.username) { $who += " (@$($chat.username))" }
  $ok = Read-Host "Gửi báo cáo chấm công cho $who, chat id $($chat.id)? Gõ y để đồng ý"
  if ($ok -ne 'y') { throw 'Đã huỷ, chưa lưu gì.' }

  # Token: DPAPI, next to the config unless the env file already names a file.
  $lines = @()
  if (Test-Path $envPath) { $lines = @(Get-Content -Path $envPath -Encoding UTF8) }
  $tokenFile = 'telegram.dpapi'
  $oldToken = $lines | Where-Object { $_ -match '^\s*TELEGRAM_TOKEN_FILE\s*=\s*(\S.*)$' } | Select-Object -Last 1
  if ($oldToken) { $tokenFile = ($oldToken -split '=', 2)[1].Trim().Trim('"', "'") }
  $tokenPath = $tokenFile
  if (-not [IO.Path]::IsPathRooted($tokenPath)) { $tokenPath = Join-Path $configDir $tokenPath }
  ConvertTo-SecureString $token -AsPlainText -Force | ConvertFrom-SecureString | Set-Content -Path $tokenPath -Encoding ASCII
  Write-Host "Đã lưu token đã mã hoá vào $tokenPath"

  # Chat id: replace the two TELEGRAM_ lines in the env file, keep every other line.
  $lines = @($lines | Where-Object { $_ -notmatch '^\s*TELEGRAM_(CHAT_ID|TOKEN_FILE)\s*=' })
  $lines += "TELEGRAM_CHAT_ID=$($chat.id)"
  $lines += "TELEGRAM_TOKEN_FILE=$tokenFile"
  [IO.File]::WriteAllText($envPath, (($lines -join "`n") + "`n"), (New-Object Text.UTF8Encoding($false)))
  Write-Host "Đã ghi chat id vào $envPath"

  $text = "✅ auto-punch đã nối với Telegram.`nTừ giờ bot báo mỗi lần chấm xong, mỗi lần không chấm được, và những ngày cần bấm tay."
  [void](Invoke-Bot $token 'sendMessage' @{ chat_id = $chat.id; text = $text })
  Write-Host 'Đã gửi tin thử. Mở Telegram xem có tin từ bot chưa.'
}
catch {
  Write-Host "LỖI: $($_.Exception.Message)" -ForegroundColor Red
  exit 1
}
