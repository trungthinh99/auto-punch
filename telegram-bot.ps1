<#
.SYNOPSIS
  Listen for clock-in / clock-out commands sent to the Telegram bot.

.DESCRIPTION
  /vao  clock in now     (before the scheduled run, or after leave by the hour)
  /ra   clock out now    (before the end of the day, the bot asks back first)

  Runs until stopped, waiting on Telegram's long polling: only outgoing calls, no open
  port. The punching itself is always punch.ps1 -Manual, which also sends the answer.

  Only the chat in TELEGRAM_CHAT_ID is obeyed. A command is dropped when it is more than
  two minutes old: Telegram keeps messages while this machine is off, and a punch must
  record the moment the person asked for, not the moment the machine came back.

  Log: logs\bot-YYYY-MM.log (the punches themselves are in logs\YYYY-MM.log).
#>
param([string]$Config)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')
if (-not $Config) { $Config = Join-Path $PSScriptRoot 'config.json' }

$script:PunchScript = Join-Path $PSScriptRoot 'punch.ps1'
$script:LogDir = Join-Path $PSScriptRoot 'logs'
$script:CommandMaxAgeSec = 120
$script:ConfirmMaxAgeSec = 300
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

function Write-Log([string]$Message, [string]$Level = 'INFO') {
  $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
  Write-Host $line
  # The month is read each time: this process outlives it.
  Add-Content -Path (Join-Path $script:LogDir "bot-$(Get-Date -Format 'yyyy-MM').log") -Value $line -Encoding UTF8
}

# Messages around a punch are a courtesy: a failure here must not stop the punch.
function Invoke-BotSafe([string]$Method, $Body) {
  try { [void](Invoke-Bot $script:Token $Method $Body 15) }
  catch { Write-Log $_.Exception.Message 'WARN' }
}

function Send-Reply([string]$Text) {
  if ($script:Cfg.label) { $Text = "[$($script:Cfg.label)] $Text" }
  Invoke-BotSafe 'sendMessage' @{ chat_id = $script:ChatId; text = $Text }
}

function Get-AgeSec([int64]$UnixTime) {
  return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $UnixTime
}

function Format-UnixTime([int64]$UnixTime) {
  return [DateTimeOffset]::FromUnixTimeSeconds($UnixTime).LocalDateTime.ToString('HH:mm dd/MM')
}

# A child process: punch.ps1 ends with "exit". It logs and answers by itself.
function Invoke-Punch([string]$Kind, [switch]$Early) {
  $psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:PunchScript, '-Kind', $Kind, '-Manual', '-Config', $script:ConfigPath)
  if ($Early) { $psArgs += '-Early' }
  Invoke-BotSafe 'sendChatAction' @{ chat_id = $script:ChatId; action = 'typing' }
  & powershell.exe $psArgs | Out-Null
  Write-Log "punch.ps1 $Kind xong, mã thoát $LASTEXITCODE."
}

function Invoke-Message($m) {
  if ([int64]$m.chat.id -ne $script:ChatId) { Write-Log "Bỏ qua tin từ chat lạ $($m.chat.id)." 'WARN'; return }

  $command = ''
  if ([string]$m.text -match '^\s*/(\w+)(@\w+)?\s*$') { $command = $Matches[1].ToLowerInvariant() }
  $kind = @{ vao = 'IN'; ra = 'OUT' }[$command]
  if (-not $kind) {
    Send-Reply ("/vao - chấm vào ngay bây giờ`n/ra - chấm ra ngay bây giờ (chưa đến giờ về thì hỏi lại)`n`n" +
      'Giờ được ghi là lúc gửi lệnh. Lịch tự động vẫn chạy; lượt nào đã chấm bằng lệnh thì lịch tự bỏ qua.')
    return
  }

  $age = Get-AgeSec $m.date
  Write-Log "Nhận /$command, gửi cách đây $age giây."
  if ($age -gt $script:CommandMaxAgeSec) {
    Send-Reply "⚠️ Lệnh /$command gửi lúc $(Format-UnixTime $m.date), giờ máy mới nhận được nên không chấm. Vẫn muốn chấm thì gửi lại."
    return
  }
  Invoke-Punch $kind
}

# The two buttons under punch.ps1's "not yet time to leave" question.
function Invoke-Callback($q) {
  if ([int64]$q.from.id -ne $script:ChatId) { Write-Log "Bỏ qua nút bấm từ người lạ $($q.from.id)." 'WARN'; return }
  Invoke-BotSafe 'answerCallbackQuery' @{ callback_query_id = $q.id }

  # A press carries no time of its own, so the question's age stands in for it.
  $age = Get-AgeSec $q.message.date
  Write-Log "Nhận nút $($q.data), câu hỏi cách đây $age giây."
  $go = $false
  if ($q.data -ne 'out-early') { $note = 'Đã bỏ, không chấm ra.' }
  elseif ($age -gt $script:ConfirmMaxAgeSec) { $note = 'Câu hỏi này đã quá 5 phút nên không chấm. Vẫn muốn chấm thì gửi lại /ra.' }
  else { $note = 'Đang chấm ra…'; $go = $true }

  # Editing the text also removes the buttons, so they cannot be pressed twice.
  Invoke-BotSafe 'editMessageText' @{ chat_id = $script:ChatId; message_id = $q.message.message_id; text = "$($q.message.text)`n→ $note" }
  if ($go) { Invoke-Punch 'OUT' -Early }
}

function Invoke-Update($u) {
  if ($u.callback_query) { Invoke-Callback $u.callback_query }
  elseif ($u.message) { Invoke-Message $u.message }
}

# ---------------------------------------------------------------- main

# Telegram serves one listener per bot: a second one would only steal its messages.
# Global: the scheduled one runs outside the signed-in session.
$mutex = New-Object Threading.Mutex($false, 'Global\AutoPunchTelegramBot')
try { $mine = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $mine = $true }
if (-not $mine) { Write-Host 'Bot đang chạy ở một cửa sổ khác.'; exit 0 }

try {
  $script:ConfigPath = (Resolve-Path $Config).Path
  $script:ConfigDir = Split-Path $ConfigPath
  $script:Cfg = Get-Content -Raw -Encoding UTF8 -Path $ConfigPath | ConvertFrom-Json
  Merge-EnvFile $Cfg
  $script:Token = Read-TelegramToken $Cfg
  $script:ChatId = [int64]$Cfg.telegram.chatId
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

  Write-Log 'Bot bắt đầu nghe lệnh.'
  Invoke-BotSafe 'setMyCommands' @{ commands = @(
      @{ command = 'vao'; description = 'Chấm vào ngay bây giờ' },
      @{ command = 'ra'; description = 'Chấm ra ngay bây giờ' }
    ) }

  $offset = [int64]0
  $lastError = $null
  while ($true) {
    try {
      $updates = @((Invoke-Bot $Token 'getUpdates' @{ offset = $offset; timeout = 50; allowed_updates = @('message', 'callback_query') } 65).result | Where-Object { $_ })
      if ($lastError) { Write-Log 'Đã nối lại Telegram.'; $lastError = $null }
    }
    catch {
      # Wi-Fi drops are routine: log each kind of error once, not every retry.
      if ($_.Exception.Message -ne $lastError) { $lastError = $_.Exception.Message; Write-Log $lastError 'WARN' }
      Start-Sleep -Seconds 10
      continue
    }
    foreach ($u in $updates) {
      $offset = [int64]$u.update_id + 1
      try { Invoke-Update $u }
      catch { Write-Log "Lỗi khi xử lý lệnh: $($_.Exception.Message)" 'ERROR' }
    }
  }
}
catch {
  Write-Log "Bot dừng: $($_.Exception.Message)" 'ERROR'
  exit 1
}
finally { $mutex.ReleaseMutex() }
