#!/bin/bash

# Windows: the Claude Notification matcher, its status, and the delivery of
# each Notification type through the real notify script. Skips without pwsh.

set -euo pipefail

SCRIPT_DIR="$(builtin cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WINDOWS_INSTALLER="$SCRIPT_DIR/../scripts/install-windows.ps1"

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

if ! command -v pwsh >/dev/null 2>&1; then
    pass "pwsh not installed; skipping Windows Claude notification type test"
    exit 0
fi

# pwsh on Windows accepts only a .ps1 file for -File.
script_dir="$(mktemp -d)"
ps_script="$script_dir/test.ps1"
trap 'rm -rf "$script_dir"' EXIT

cat > "$ps_script" <<'EOF'
param([string]$InstallerPath)

$ErrorActionPreference = "Stop"
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("code-notify-types-" + [guid]::NewGuid().ToString())
$mandatory = "agent_needs_input|quota_auto_resume_stale|quota_auto_resume_disabled"

try {
    $env:USERPROFILE = $testRoot
    $env:CLAUDE_HOME = Join-Path $testRoot ".claude"
    $env:CLAUDE_AUTO_ACCEPT = $null
    $env:CODE_NOTIFY_NOTIFICATION_RATE_LIMIT_SECONDS = "180"
    $env:CODE_NOTIFY_BANNER_WORDING = $null
    $env:CODE_NOTIFY_VOICE_WORDING = $null
    $env:OPENCODE = $null
    $env:OPENCODE_PID = $null

    $content = Get-Content -Raw $InstallerPath
    if ($content -notmatch '(?ms)\$mainScript = @''\r?\n(?<module>.*?)\r?\n''@') { throw "could not extract the module" }
    Invoke-Expression ($Matches['module'] -replace '(?ms)\r?\nExport-ModuleMember -Function @\(.*?\)\s*$', '')
    if ($content -notmatch '(?ms)\$notifyScript = @''\r?\n(?<notify>.*?)\r?\n''@') { throw "could not extract the notify script" }
    $notify = $Matches['notify']

    $script:ClaudeHome = $env:CLAUDE_HOME
    $script:NotificationsDir = Join-Path $script:ClaudeHome "notifications"
    $script:SettingsFile = Join-Path $script:ClaudeHome "settings.json"
    $script:NotifyTypesFile = Join-Path $script:NotificationsDir "notify-types"
    New-Item -ItemType Directory -Path $script:NotificationsDir -Force | Out-Null

    function Send-Notification { param([string]$Title, [string]$Message, [string]$Type) }
    function Set-Types { param([string]$Types) Set-Content $script:NotifyTypesFile $Types -Encoding ASCII }

    # --- matcher ---
    $cases = @(
        @("", "idle_prompt|$mandatory"),
        @("idle_prompt|permission_prompt|ask_user|SubagentStop", "idle_prompt|$mandatory"),
        @("permission_prompt", $mandatory),
        @("SubagentStart", $mandatory),
        @("auth_success|elicitation_dialog", "auth_success|auth_storage_failure|elicitation_dialog|elicitation_url_dialog|$mandatory")
    )
    foreach ($case in $cases) {
        if ($case[0]) { Set-Types $case[0] }
        $actual = Get-ClaudeNotificationMatcher
        if ($actual -cne $case[1]) { throw "matcher for '$($case[0])': $actual" }
    }

    # --- outdated install, refresh, repeat, off ---
    Set-Types "idle_prompt"
    if (Test-ClaudeHooksOutdated) { throw "no settings file should not read as outdated" }
    Enable-Notifications -Tool "claude" 6>$null | Out-Null
    if (-not (Test-NotificationsEnabled -Tool "claude")) { throw "a new install should be current" }
    if (Test-ClaudeHooksOutdated) { throw "a new install should not be outdated" }
    $status = Show-Status -Tool "claude" 6>&1 | Out-String
    if ($status -notmatch "Usage limit alerts: ENABLED" -or $status -notmatch "Agent input alerts: disabled") {
        throw "status should describe the coverage: $status"
    }

    $settings = Get-Content $script:SettingsFile -Raw | ConvertFrom-Json
    foreach ($entry in $settings.hooks.Notification) { $entry.matcher = "idle_prompt" }
    $settings.hooks.Notification = @($settings.hooks.Notification) + [PSCustomObject]@{
        matcher = "idle_prompt"
        hooks = @([PSCustomObject]@{ type = "command"; command = "echo mine" })
    }
    $settings | ConvertTo-Json -Depth 10 | Set-Content $script:SettingsFile -Encoding UTF8
    if (Test-NotificationsEnabled -Tool "claude") { throw "the old matcher should not read as current" }
    if (-not (Test-ClaudeHooksOutdated)) { throw "the old matcher should read as outdated" }
    $status = Show-Status -Tool "claude" 6>&1 | Out-String
    if ($status -notmatch "REFRESH NEEDED \(run: cn on claude\)") { throw "status should ask for a refresh: $status" }

    Enable-Notifications -Tool "claude" 6>$null | Out-Null
    Enable-Notifications -Tool "claude" 6>$null | Out-Null
    $settings = Get-Content $script:SettingsFile -Raw | ConvertFrom-Json
    if (@($settings.hooks.Notification).Count -ne 2) { throw "refresh should keep one managed hook and the user's own" }
    if (-not (Test-NotificationsEnabled -Tool "claude")) { throw "refresh should make the hooks current" }

    Disable-Notifications -Tool "claude" 6>$null | Out-Null
    if (Test-ClaudeHooksOutdated) { throw "the user's own hook should not read as an outdated install" }
    $settings = Get-Content $script:SettingsFile -Raw | ConvertFrom-Json
    if (@($settings.hooks.Notification).Count -ne 1) { throw "off should keep only the user's own hook" }

    # --- delivery: run the notify script without its desktop, voice and sound calls ---
    $notifyFile = Join-Path $testRoot "notify.ps1"
    $traced = $notify
    foreach ($call in @("Send-DesktopNotification", "Send-VoiceNotificationLocal", "Send-SoundNotificationLocal", "Send-ChannelDeliveryLocal")) {
        $pattern = "(?m)^$call\s*`$"
        if ([regex]::Matches($traced, $pattern).Count -ne 1) { throw "expected one $call call in the notify script" }
        $replacement = ""
        if ($call -eq "Send-DesktopNotification") {
            $replacement = '$subtype = if ($HookType -eq "notification") { Get-NotificationSubtype } else { "-" }; ' +
                'Add-Content -Path (Join-Path $env:USERPROFILE "trace") -Value "$HookType|$subtype|$(Test-PersistentNotification)|$Title|$Message|$VoiceMessage"'
        }
        $traced = $traced -replace $pattern, $replacement
    }
    Set-Content $notifyFile $traced -Encoding UTF8
    $trace = Join-Path $testRoot "trace"
    $persistFile = Join-Path $script:NotificationsDir "persist-types"
    $pwsh = (Get-Process -Id $PID).Path

    function Invoke-Notify {
        param([string]$Payload, [string]$Hook = "notification")
        Remove-Item $trace -Force -ErrorAction SilentlyContinue
        $Payload | & $pwsh -NoProfile -File $notifyFile $Hook claude my_proj | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "the notify script failed for $Payload" }
        if (Test-Path $trace) { return [string](Get-Content $trace -Raw).Trim() }
        return ""
    }
    function New-Payload {
        param([string]$Type)
        return '{"hook_event_name":"Notification","notification_type":"' + $Type + '","type":"permission_prompt","error":"server_error","title":"s3cret","message":"s3cret idle_prompt"}'
    }
    function Assert-Notify {
        param([string]$Label, [string]$Payload, [string]$Pattern, [string]$Hook = "notification")
        $actual = Invoke-Notify $Payload $Hook
        if ($actual -cnotmatch $Pattern) { throw "${Label}: expected $Pattern, got '$actual'" }
        if ($actual -match "s3cret") { throw "${Label}: payload text reached the alert" }
    }

    foreach ($round in 1..2) {
        Assert-Notify "stale $round" (New-Payload "quota_auto_resume_stale") '^StopFailure\|-\|False\|[^|]*Usage Limit Reset\|[^|]*Press Enter to resume[^|]*\|[^|]*Press Enter to resume'
        Assert-Notify "disabled $round" (New-Payload "quota_auto_resume_disabled") '^StopFailure\|-\|False\|[^|]*Automatic Resume Ended\|[^|]*stopped retrying[^|]*\|[^|]*stopped retrying'
        Assert-Notify "url $round" (New-Payload "elicitation_url_dialog") '^notification\|elicitation_dialog\|False\|[^|]*\|[^|]*(open a link|a link for you to open)[^|]*\|[^|]*(open a link|a link for you to open)'
    }
    Assert-Notify "storage failure" (New-Payload "auth_storage_failure") '^notification\|auth_storage_failure\|False\|.*sav'
    Assert-Notify "idle" (New-Payload "idle_prompt") '^notification\|idle_prompt\|'
    if (Invoke-Notify (New-Payload "idle_prompt")) { throw "a repeated idle alert should be throttled" }
    Assert-Notify "unknown type" (New-Payload "quota_auto_resume_fired") '^notification\|notification\|'
    foreach ($round in 1..2) {
        Assert-Notify "approval $round" '{"hook_event_name":"PermissionRequest","notification_type":"quota_auto_resume_stale","tool_input":{"command":"echo idle_prompt"}}' '^notification\|permission_prompt\|'
    }

    # Only a top-level autoAccepted flag silences an alert.
    Assert-Notify "autoAccepted argument" '{"hook_event_name":"PermissionRequest","tool_name":"mcp__demo__send","tool_input":{"autoAccepted":true}}' '^notification\|permission_prompt\|'
    if (Invoke-Notify '{"hook_event_name":"PermissionRequest","autoAccepted": true}') { throw "an automatically accepted event should stay silent" }

    # Some error classes have wording that names the cause; the others stay general.
    $causes = @{
        authentication_failed = "could not authenticate"
        oauth_org_not_allowed = "organization does not allow this"
        account_on_hold = "account is on hold"
        billing_error = "billing"
        cloud_credential_error = "could not load your cloud credentials"
        server_error = "[^|]"
    }
    foreach ($class in $causes.Keys) {
        $body = '{"hook_event_name":"StopFailure","error":"' + $class + '","error_details":"s3cret"}'
        Assert-Notify $class $body ('^error\|-\|False\|[^|]*Error\|[^|]*' + $causes[$class] + '[^|]*\|[^|]*' + $causes[$class]) "StopFailure"
    }

    # agent_needs_input follows ask_user and permission_prompt.
    if (Invoke-Notify (New-Payload "agent_needs_input")) { throw "agent input should be off by default" }
    foreach ($type in @("ask_user", "permission_prompt")) {
        Set-Types "idle_prompt|$type"
        Set-Content $persistFile $type -Encoding ASCII
        foreach ($round in 1..2) {
            Assert-Notify "agent input with $type" (New-Payload "agent_needs_input") '^notification\|agent_needs_input\|True\|.*needs your input'
        }
        Set-Types "idle_prompt|$(if ($type -eq 'ask_user') { 'permission_prompt' } else { 'ask_user' })"
        Assert-Notify "agent input, other type sticky" (New-Payload "agent_needs_input") '^notification\|agent_needs_input\|False\|'
    }
    # Hand-edited spacing must read the same in status and at delivery.
    Set-Types "idle_prompt | ask_user | permission_prompt"
    Set-Content $persistFile "stop | permission_prompt" -Encoding ASCII
    Enable-Notifications -Tool "claude" 6>$null | Out-Null
    $status = Show-Status -Tool "claude" 6>&1 | Out-String
    if ($status -notmatch "Agent input alerts: ENABLED") { throw "status should accept spaced alert types: $status" }
    Assert-Notify "agent input, spaced types" (New-Payload "agent_needs_input") '^notification\|agent_needs_input\|True\|'

    Set-Content $persistFile "auth_success|stop" -Encoding ASCII
    $env:CODE_NOTIFY_NOTIFICATION_RATE_LIMIT_SECONDS = "0"
    Assert-Notify "sticky storage failure" (New-Payload "auth_storage_failure") '^notification\|auth_storage_failure\|True\|'
    Assert-Notify "quota is never sticky" (New-Payload "quota_auto_resume_stale") '^StopFailure\|-\|False\|'

    $until = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 600
    Set-Content (Join-Path $script:NotificationsDir "snooze-until") $until -Encoding ASCII
    if (Invoke-Notify (New-Payload "quota_auto_resume_stale")) { throw "snooze should silence a quota alert" }

    Write-Output "OK"
} finally {
    Remove-Item -Recurse -Force $testRoot -ErrorAction SilentlyContinue
}
EOF

output="$(pwsh -NoProfile -File "$ps_script" "$WINDOWS_INSTALLER")" ||
    fail "pwsh notification type test failed: $output"
[[ "$output" == *"OK"* ]] || fail "unexpected output: $output"

pass "Windows Claude notification types"
