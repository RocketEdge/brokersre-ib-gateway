<#
.SYNOPSIS
Guided install of IB Gateway (brokersre-ib-gateway) on this Windows computer.
.DESCRIPTION
Checks the computer, creates the gateway folder, asks for the IBKR username and password with a
hidden prompt, writes them as two secret files (UTF-8, no byte-order mark, no newline), restricts
that folder to your Windows account, writes compose.yaml (API on 127.0.0.1 only), builds the
gateway image from this repository when it is not on this computer, starts the gateway and
tells you in plain words what it is doing, including when to approve the 2FA prompt on your
phone. Safe to run again: existing secrets are kept unless you pass -ResetSecrets, and a
differing compose.yaml is never replaced unless you pass -Force. With -WhatIf nothing is created,
changed, asked or started.

The kit never automates 2FA, never restarts a running gateway and never places an order.

Works on Windows PowerShell 5.1 and PowerShell 7. If Windows refuses to run the script, allow
scripts for this window only:  Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.PARAMETER Path
Gateway folder. Default C:\BrokerSRE\gateway.
.PARAMETER ImageRef
Image to run. Default brokersre-ib-gateway:stable, which setup builds from this repository
(..\scripts\build-image.ps1) when it is not on this computer; RocketEdge no longer distributes
a public image. In
production name a digest in your own private registry (<registry>/...@sha256:...).
.PARAMETER Live
Live trading (API on 127.0.0.1:4001). Without it: paper trading (127.0.0.1:4002).
.PARAMETER AllowApiOrders
Let API clients place orders (READ_ONLY_API=no). Without it the API is read-only.
.PARAMETER TimeZone
IANA time zone of the gateway; the daily restart time is in this zone. Default America/New_York.
Change TimeZone and AutoRestartTime together: the default 08:15 PM is the US stock pause only in
New York time (in Asia/Singapore it falls in US trading hours and, in US summer, in IBKR's Asian
evening reset). A gateway that trades US stocks keeps America/New_York with 08:15 PM.
.PARAMETER AutoRestartTime
IBC daily restart time with a two-digit hour. Default '08:15 PM': in New York time it is inside
the 20:00-21:00 ET pause of US stocks (IBKR trades them 21:00-20:00 ET since 2026-12-06).
Keep it outside the IBKR reset windows.
.PARAMETER Runtime
Auto (default), DockerDesktop or WslEngine (Docker Engine inside a WSL 2 distribution).
.PARAMETER Distro
WSL distribution to use with WslEngine. Default: the first one whose docker answers.
.PARAMETER ResetSecrets
Ask for the credentials again and replace the secret files.
.PARAMETER NoStart
Write the files but do not start the gateway.
.PARAMETER Force
Replace an existing compose.yaml that differs (a backup is kept).
.PARAMETER LoginTimeoutSeconds
How long to follow the login before returning. Default 900.
.PARAMETER UserNameSecure
Username as a SecureString instead of the prompt (automation and tests; never plain text).
.PARAMETER PasswordSecure
Password as a SecureString instead of the prompt (automation and tests; never plain text).
.OUTPUTS
None. Exit code 0: done (or -NoStart / -WhatIf). 1: a prerequisite failed or an error occurred.
2: the gateway was started but is not logged in (2FA not approved in time, rejected login, ...).
.EXAMPLE
.\setup.ps1
Paper trading in C:\BrokerSRE\gateway.
.EXAMPLE
.\setup.ps1 -WhatIf
Shows what would happen without changing anything.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$Path = 'C:\BrokerSRE\gateway',
    [string]$ImageRef = 'brokersre-ib-gateway:stable',
    [switch]$Live,
    [switch]$AllowApiOrders,
    [string]$TimeZone = 'America/New_York',
    [string]$AutoRestartTime = '08:15 PM',
    [ValidateSet('Auto', 'DockerDesktop', 'WslEngine')][string]$Runtime = 'Auto',
    [string]$Distro = '',
    [switch]$ResetSecrets,
    [switch]$NoStart,
    [switch]$Force,
    [ValidateRange(30, 86400)][int]$LoginTimeoutSeconds = 900,
    [System.Security.SecureString]$UserNameSecure,
    [System.Security.SecureString]$PasswordSecure
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module -Name (Join-Path $PSScriptRoot 'BrokerSre.Gateway.psd1') -Force -DisableNameChecking
$result = Invoke-GwSetup @PSBoundParameters
exit $result.ExitCode
