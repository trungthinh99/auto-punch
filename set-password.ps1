<#
.SYNOPSIS
  Save the company HR password for punch.ps1, encrypted with DPAPI.

.DESCRIPTION
  Only this Windows user on this machine can decrypt the file. Run it again after
  changing the HR password. Task Scheduler must run punch.ps1 as this same user.
#>
param([string]$Path)

# Windows PowerShell 5.1 leaves $PSScriptRoot empty inside param defaults.
if (-not $Path) { $Path = Join-Path $PSScriptRoot 'password.dpapi' }

$sec = Read-Host 'Mật khẩu Company HR' -AsSecureString
$sec | ConvertFrom-SecureString | Set-Content -Path $Path -Encoding ASCII
Write-Host "Đã lưu mật khẩu đã mã hoá vào $Path"
