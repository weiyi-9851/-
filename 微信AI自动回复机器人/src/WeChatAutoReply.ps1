param(
    [Parameter(Mandatory = $false)]
    [string]$ConfigPath = "",

    [Parameter(Mandatory = $false)]
    [switch]$SelfTest,

    [Parameter(Mandatory = $false)]
    [switch]$TestAI,

    [Parameter(Mandatory = $false)]
    [string]$TestSelectContact = ""
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path (Split-Path -Parent $PSScriptRoot) "config.json"
}

$ProjectRoot = Split-Path -Parent $PSScriptRoot
$StopFile = Join-Path $ProjectRoot "STOP"
$LogDir = Join-Path $ProjectRoot "logs"
if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir | Out-Null
}
$LogFile = Join-Path $LogDir ((Get-Date).ToString("yyyy-MM-dd") + ".log")

function Write-BotLog {
    param([string]$Level, [string]$Message)
    $line = "{0} [{1}] {2}" -f (Get-Date).ToString("yyyy-MM-dd HH:mm:ss.fff"), $Level.ToUpperInvariant(), $Message
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    throw "Config file not found: $ConfigPath"
}

$Config = Get-Content -Raw -Encoding UTF8 -LiteralPath $ConfigPath | ConvertFrom-Json

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms

$nativeSource = @'
using System;
using System.Runtime.InteropServices;

public static class WeChatBotNative
{
    [StructLayout(LayoutKind.Sequential)]
    public struct POINT
    {
        public int X;
        public int Y;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr FindWindow(string className, string windowName);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int command);

    [DllImport("user32.dll")]
    public static extern bool IsWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool GetCursorPos(out POINT point);

    [DllImport("user32.dll")]
    public static extern bool SetCursorPos(int x, int y);

    [DllImport("user32.dll")]
    public static extern void mouse_event(uint flags, uint dx, uint dy, uint data, UIntPtr extraInfo);
}
'@
Add-Type -TypeDefinition $nativeSource

function Get-TextHash {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "")
    }
    finally {
        $sha.Dispose()
    }
}

function Get-ContactToken {
    param([string]$Contact)
    return (Get-TextHash $Contact).Substring(0, 10)
}

function New-PropertyCondition {
    param($Property, $Value)
    return New-Object Windows.Automation.PropertyCondition($Property, $Value)
}

function Get-WeChatRoot {
    $handle = [WeChatBotNative]::FindWindow("Qt51514QWindowIcon", [string]$Config.wechat.window_title)
    if ($handle -eq [IntPtr]::Zero) {
        return $null
    }
    try {
        $root = [Windows.Automation.AutomationElement]::FromHandle($handle)
        if ($null -eq $root -or $root.Current.ClassName -ne "mmui::MainWindow") {
            return $null
        }
        return [pscustomobject]@{ Handle = $handle; Root = $root }
    }
    catch {
        return $null
    }
}

function Request-WeChatMainWindow {
    try {
        $weChat = Get-Process -Name "Weixin" -ErrorAction SilentlyContinue |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_.Path) } |
            Select-Object -First 1
        if ($null -eq $weChat) {
            Write-BotLog "wait" "WeChat is not running; please open and sign in to WeChat"
            return
        }

        # Starting the existing WeChat executable again asks the running instance
        # to restore its main window from the notification area.
        Start-Process -FilePath $weChat.Path | Out-Null
        Write-BotLog "info" "requested WeChat to show its main window"
    }
    catch {
        Write-BotLog "wait" "could not restore WeChat automatically; please click the WeChat tray icon"
    }
}

function Find-ByAutomationId {
    param($Root, [string]$AutomationId)
    $condition = New-PropertyCondition ([Windows.Automation.AutomationElement]::AutomationIdProperty) $AutomationId
    return $Root.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
}

function Find-ByClassName {
    param($Root, [string]$ClassName)
    $condition = New-PropertyCondition ([Windows.Automation.AutomationElement]::ClassNameProperty) $ClassName
    return $Root.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
}

function Get-SessionSignature {
    param([string]$AccessibleName, [string]$Contact)

    $parts = @($AccessibleName -split "[\r\n]+" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $kept = New-Object System.Collections.ArrayList
    foreach ($part in $parts) {
        if ($part -eq $Contact) { continue }
        if (@($Config.wechat.session_status_labels) -contains $part) { continue }
        if ($part -match [string]$Config.wechat.time_label_regex) { continue }
        [void]$kept.Add($part)
    }
    return Get-TextHash (($kept.ToArray()) -join "`n")
}

function Get-Sessions {
    param($Root)
    $sessionList = Find-ByAutomationId $Root "session_list"
    if ($null -eq $sessionList) { return @() }

    $classCondition = New-PropertyCondition ([Windows.Automation.AutomationElement]::ClassNameProperty) "mmui::ChatSessionCell"
    $items = $sessionList.FindAll([Windows.Automation.TreeScope]::Descendants, $classCondition)
    $result = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $items.Count; $i++) {
        $item = $items.Item($i)
        $id = $item.Current.AutomationId
        if (-not $id.StartsWith("session_item_")) { continue }
        $contact = $id.Substring("session_item_".Length)
        if ([string]::IsNullOrWhiteSpace($contact)) { continue }
        $hasUnreadLabel = ($item.Current.Name -match [string]$Config.wechat.unread_label_regex)
        try {
            $runtimeId = ($item.GetRuntimeId() -join ".")
        }
        catch {
            $runtimeId = "index-$i"
        }
        [void]$result.Add([pscustomobject]@{
            Key = $contact + "|" + $runtimeId
            Contact = $contact
            Signature = Get-SessionSignature $item.Current.Name $contact
            HasUnreadLabel = $hasUnreadLabel
            Element = $item
        })
    }
    return @($result.ToArray())
}

function Test-ContactAllowed {
    param([string]$Contact)

    if (@($Config.wechat.block_list) -contains $Contact) { return $false }
    if ($Config.wechat.reply_scope -eq "allowlist") {
        return (@($Config.wechat.allow_list) -contains $Contact)
    }
    return $true
}

function Select-Session {
    param($Root, [string]$Contact, $Element = $null)
    $item = $Element
    if ($null -eq $item) {
        $item = Find-ByAutomationId $Root ("session_item_" + $Contact)
    }
    if ($null -eq $item) { return $false }

    try {
        $pattern = $item.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern)
        $pattern.Invoke()
        Start-Sleep -Milliseconds ([int]$Config.wechat.switch_wait_ms)
        return $true
    }
    catch {
        try {
            $selection = $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern)
            $selection.Select()
            Start-Sleep -Milliseconds ([int]$Config.wechat.switch_wait_ms)
            return $true
        }
        catch {
            return $false
        }
    }
}

function Click-SessionElement {
    param($Window, $Element)
    if ($null -eq $Element) { return $false }
    try {
        $rect = $Element.Current.BoundingRectangle
        if ($Element.Current.IsOffscreen -or $rect.Width -lt 20 -or $rect.Height -lt 20) {
            return $false
        }
        $x = [int]($rect.Left + [Math]::Min(80, $rect.Width / 2))
        $y = [int]($rect.Top + ($rect.Height / 2))
        if ($x -lt 0 -or $y -lt 0) { return $false }

        $oldPoint = New-Object WeChatBotNative+POINT
        [void][WeChatBotNative]::GetCursorPos([ref]$oldPoint)
        [void][WeChatBotNative]::ShowWindow($Window.Handle, 9)
        [void][WeChatBotNative]::SetForegroundWindow($Window.Handle)
        Start-Sleep -Milliseconds 120
        [void][WeChatBotNative]::SetCursorPos($x, $y)
        [WeChatBotNative]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 40
        [WeChatBotNative]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds ([int]$Config.wechat.switch_wait_ms)
        [void][WeChatBotNative]::SetCursorPos($oldPoint.X, $oldPoint.Y)
        return $true
    }
    catch {
        return $false
    }
}

function Restore-NeutralChat {
    param($Window)
    if (-not [bool]$Config.wechat.restore_neutral_chat) { return $true }
    $neutralChat = [string]$Config.wechat.neutral_chat
    if ([string]::IsNullOrWhiteSpace($neutralChat)) { return $true }
    if ((Get-CurrentChatName $Window.Root) -eq $neutralChat) { return $true }
    return Select-Session $Window.Root $neutralChat
}

function Get-CurrentChatName {
    param($Root)
    $id = "content_view.top_content_view.title_h_view.left_v_view.left_content_v_view.left_ui_.big_title_line_h_view.current_chat_name_label"
    $title = Find-ByAutomationId $Root $id
    if ($null -eq $title) { return "" }
    return $title.Current.Name
}

function Wait-ForChatName {
    param($Root, [string]$Contact)
    $timeoutMs = 3500
    if ($null -ne $Config.wechat.switch_timeout_ms) {
        $timeoutMs = [int]$Config.wechat.switch_timeout_ms
    }
    $deadline = [DateTime]::UtcNow.AddMilliseconds($timeoutMs)
    do {
        if ((Get-CurrentChatName $Root) -eq $Contact) { return $true }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $deadline)
    return $false
}

function Get-ChatSnapshot {
    param($Root)
    $messageList = Find-ByAutomationId $Root "chat_message_list"
    if ($null -eq $messageList) { return $null }

    $items = $messageList.FindAll([Windows.Automation.TreeScope]::Children, [Windows.Automation.Condition]::TrueCondition)
    $lastMessage = $null
    for ($i = $items.Count - 1; $i -ge 0; $i--) {
        $candidate = $items.Item($i)
        $className = $candidate.Current.ClassName
        if ($className -eq "mmui::ChatItemView") { continue }
        if ($className -match "^mmui::Chat.+ItemView$") {
            $lastMessage = $candidate
            break
        }
    }
    if ($null -eq $lastMessage) { return $null }

    $context = New-Object System.Collections.ArrayList
    for ($i = $items.Count - 1; $i -ge 0 -and $context.Count -lt [int]$Config.ai.context_message_count; $i--) {
        $candidate = $items.Item($i)
        if ($candidate.Current.ClassName -eq "mmui::ChatTextItemView") {
            $text = $candidate.Current.Name.Trim()
            if (-not [string]::IsNullOrWhiteSpace($text)) {
                $context.Insert(0, $text)
            }
        }
    }

    return [pscustomobject]@{
        IsText = ($lastMessage.Current.ClassName -eq "mmui::ChatTextItemView")
        Text = $lastMessage.Current.Name.Trim()
        MessageClass = $lastMessage.Current.ClassName
        Context = @($context.ToArray())
    }
}

function Test-SensitiveMessage {
    param([string]$Text)
    if (-not [bool]$Config.safety.sensitive_mode) { return $false }
    foreach ($keyword in @($Config.safety.sensitive_keywords)) {
        if (-not [string]::IsNullOrWhiteSpace($keyword) -and $Text.Contains([string]$keyword)) {
            return $true
        }
    }
    return $false
}

function Get-ApiKey {
    $name = [string]$Config.ai.api_key_env
    if ([string]::IsNullOrWhiteSpace($name)) { return "" }

    $value = [Environment]::GetEnvironmentVariable($name, "Process")
    if ([string]::IsNullOrWhiteSpace($value)) {
        $value = [Environment]::GetEnvironmentVariable($name, "User")
    }
    if ([string]::IsNullOrWhiteSpace($value)) {
        $value = [Environment]::GetEnvironmentVariable($name, "Machine")
    }
    return $value
}

function Invoke-AiReply {
    param([string]$Contact, [string[]]$Context)

    $baseUrl = ([string]$Config.ai.base_url).TrimEnd("/")
    $model = [string]$Config.ai.model
    if ($baseUrl -match "YOUR-AI-ENDPOINT" -or $model -eq "YOUR_MODEL_NAME") {
        throw "AI endpoint or model is not configured in config.json"
    }

    $apiKey = Get-ApiKey
    if (-not [string]::IsNullOrWhiteSpace([string]$Config.ai.api_key_env) -and [string]::IsNullOrWhiteSpace($apiKey)) {
        throw "AI API key environment variable is missing: $($Config.ai.api_key_env)"
    }

    $historyLines = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $Context.Count; $i++) {
        [void]$historyLines.Add(("{0}. {1}" -f ($i + 1), $Context[$i]))
    }
    $contactHint = ""
    if ([bool]$Config.privacy.send_contact_name_to_ai) {
        $contactHint = "`nChat contact: " + $Contact
    }
    $userPrompt = "Below is a private WeChat chat excerpt, oldest to newest. Reply only to the newest message.$contactHint`n`n" + (($historyLines.ToArray()) -join "`n")

    $systemPrompt = [string]$Config.ai.system_prompt
    if ($null -ne $Config.ai.contact_personas) {
        $personaProperty = $Config.ai.contact_personas.PSObject.Properties | Where-Object { $_.Name -eq $Contact } | Select-Object -First 1
        if ($null -ne $personaProperty -and -not [string]::IsNullOrWhiteSpace([string]$personaProperty.Value)) {
            $systemPrompt += "`n`n联系人专属回复风格：" + [string]$personaProperty.Value
        }
    }

    $bodyObject = @{ model = $model }
    $apiMode = [string]$Config.ai.api_mode
    $streamReply = ""
    if ($response -is [string] -and $response -match "(?m)^data:") {
        $streamParts = New-Object System.Collections.ArrayList
        foreach ($line in ($response -split "[\r\n]+")) {
            if (-not $line.StartsWith("data:")) { continue }
            $payload = $line.Substring(5).Trim()
            if ([string]::IsNullOrWhiteSpace($payload) -or $payload -eq "[DONE]") { continue }
            try {
                $chunk = $payload | ConvertFrom-Json
                foreach ($choice in @($chunk.choices)) {
                    $piece = ""
                    if ($null -ne $choice.delta) {
                        $piece = [string]$choice.delta.content
                    }
                    elseif ($null -ne $choice.message) {
                        $piece = [string]$choice.message.content
                    }
                    if (-not [string]::IsNullOrWhiteSpace($piece)) {
                        [void]$streamParts.Add($piece)
                    }
                }
            }
            catch {
                continue
            }
        }
        $streamReply = (($streamParts.ToArray()) -join "")
        if ([string]::IsNullOrWhiteSpace($streamReply)) {
            throw "Provider returned an empty SSE stream with no reply text"
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($streamReply)) {
        $reply = $streamReply
    }
    elseif ($apiMode -eq "responses") {
        $bodyObject["instructions"] = $systemPrompt
        $bodyObject["input"] = $userPrompt
        $bodyObject["store"] = $false
        $bodyObject["max_output_tokens"] = [int]$Config.ai.max_output_tokens
        $bodyObject["reasoning"] = @{ effort = [string]$Config.ai.reasoning_effort }
        $bodyObject["safety_identifier"] = "wechat_" + (Get-ContactToken $Contact)
        $apiPath = "/responses"
    }
    else {
        if ([bool]$Config.ai.send_temperature) {
            $bodyObject["temperature"] = [double]$Config.ai.temperature
        }
        $bodyObject["messages"] = @(
            @{ role = "system"; content = $systemPrompt },
            @{ role = "user"; content = $userPrompt }
        )
        $bodyObject["max_tokens"] = [int]$Config.ai.max_output_tokens
        $bodyObject["stream"] = $false
        $apiPath = "/chat/completions"
    }
    $json = $bodyObject | ConvertTo-Json -Depth 8 -Compress
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $headers = @{}
    if (-not [string]::IsNullOrWhiteSpace($apiKey)) {
        $headers["Authorization"] = "Bearer " + $apiKey
    }

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $response = $null
    $maxAttempts = [Math]::Max(1, [int]$Config.ai.max_api_attempts)
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            # Windows PowerShell 5.1 can decode JSON as Latin-1 when a gateway
            # omits charset=UTF-8, turning Chinese text into mojibake. Read the
            # raw response bytes and decode them explicitly as UTF-8.
            $webResponse = Invoke-WebRequest -UseBasicParsing -Method Post -Uri ($baseUrl + $apiPath) -Headers $headers -ContentType "application/json; charset=utf-8" -Body $bodyBytes -TimeoutSec ([int]$Config.ai.timeout_seconds)
            $responseText = ""
            if ($null -ne $webResponse.RawContentStream) {
                $rawStream = $webResponse.RawContentStream
                if ($rawStream.CanSeek) { $rawStream.Position = 0 }
                $reader = New-Object IO.StreamReader($rawStream, [Text.Encoding]::UTF8)
                try {
                    $responseText = $reader.ReadToEnd()
                }
                finally {
                    $reader.Dispose()
                }
            }
            else {
                $responseText = [string]$webResponse.Content
            }
            if ([string]::IsNullOrWhiteSpace($responseText)) {
                throw "Provider returned an empty HTTP response"
            }
            $response = $responseText | ConvertFrom-Json
            break
        }
        catch {
            $statusCode = 0
            $providerDetail = ""
            if ($null -ne $_.Exception.Response) {
                $statusCode = [int]$_.Exception.Response.StatusCode
                try {
                    $stream = $_.Exception.Response.GetResponseStream()
                    if ($null -ne $stream) {
                        $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)
                        try {
                            $providerDetail = $reader.ReadToEnd()
                        }
                        finally {
                            $reader.Dispose()
                        }
                    }
                }
                catch {
                    $providerDetail = ""
                }
            }
            $retryable = @(429, 502, 503, 504) -contains $statusCode
            if (-not $retryable -or $attempt -ge $maxAttempts) {
                if (-not [string]::IsNullOrWhiteSpace($providerDetail)) {
                    try {
                        $errorPayload = $providerDetail | ConvertFrom-Json
                        if (-not [string]::IsNullOrWhiteSpace([string]$errorPayload.error.message)) {
                            $providerDetail = [string]$errorPayload.error.message
                        }
                        elseif (-not [string]::IsNullOrWhiteSpace([string]$errorPayload.message)) {
                            $providerDetail = [string]$errorPayload.message
                        }
                    }
                    catch {
                        $providerDetail = [regex]::Replace($providerDetail, "<[^>]+>", " ")
                    }
                    $providerDetail = [regex]::Replace($providerDetail, "\s+", " ").Trim()
                    if ($providerDetail.Length -gt 300) {
                        $providerDetail = $providerDetail.Substring(0, 300)
                    }
                    throw "API request failed: status=$statusCode detail=$providerDetail"
                }
                throw
            }
            $delaySeconds = [int]([double]$Config.ai.retry_base_seconds * [Math]::Pow(2, $attempt - 1))
            Write-BotLog "retry" "api_status=$statusCode attempt=$attempt/$maxAttempts delay_seconds=$delaySeconds"
            Start-Sleep -Seconds $delaySeconds
        }
    }
    if ($null -ne $response.error) {
        $providerMessage = [string]$response.error.message
        if ([string]::IsNullOrWhiteSpace($providerMessage)) {
            $providerMessage = "The provider returned an error payload"
        }
        throw "Provider error: $providerMessage"
    }
    if ($apiMode -eq "responses") {
        $replyParts = New-Object System.Collections.ArrayList
        foreach ($outputItem in @($response.output)) {
            if ([string]$outputItem.type -ne "message") { continue }
            foreach ($contentItem in @($outputItem.content)) {
                if ([string]$contentItem.type -eq "output_text" -and -not [string]::IsNullOrWhiteSpace([string]$contentItem.text)) {
                    [void]$replyParts.Add([string]$contentItem.text)
                }
            }
        }
        $reply = (($replyParts.ToArray()) -join "`n")
    }
    else {
        [array]$choiceItems = @($response.choices)
        if ($choiceItems.Count -eq 0 -or $null -eq $choiceItems[0].message) {
            throw "Provider returned no choices or message content"
        }
        $reply = [string]$choiceItems[0].message.content
    }
    $reply = $reply.Trim()
    if ([string]::IsNullOrWhiteSpace($reply)) {
        throw "AI returned an empty reply"
    }
    if ($reply.Length -gt [int]$Config.ai.max_reply_chars) {
        $reply = $reply.Substring(0, [int]$Config.ai.max_reply_chars)
    }
    return $reply
}

function Send-WeChatText {
    param($Window, [string]$Reply)

    $input = Find-ByAutomationId $Window.Root "chat_input_field"
    if ($null -eq $input) { return "input-not-found" }

    $valuePattern = $input.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    $existing = [string]$valuePattern.Current.Value
    if (-not [string]::IsNullOrWhiteSpace($existing)) {
        return "draft-present"
    }

    $previousWindow = [WeChatBotNative]::GetForegroundWindow()
    try {
        [void][WeChatBotNative]::ShowWindow($Window.Handle, 9)
        [void][WeChatBotNative]::SetForegroundWindow($Window.Handle)
        Start-Sleep -Milliseconds 180
        $input.SetFocus()
        $valuePattern.SetValue($Reply)
        Start-Sleep -Milliseconds 120

        if ([string]$Config.wechat.send_shortcut -eq "ctrl-enter") {
            [System.Windows.Forms.SendKeys]::SendWait("^{ENTER}")
        }
        else {
            [System.Windows.Forms.SendKeys]::SendWait("{ENTER}")
        }
        Start-Sleep -Milliseconds ([int]$Config.wechat.send_wait_ms)

        $remaining = [string]$valuePattern.Current.Value
        if (-not [string]::IsNullOrWhiteSpace($remaining)) {
            return "send-not-confirmed"
        }
        return "sent"
    }
    finally {
        if ($previousWindow -ne [IntPtr]::Zero -and $previousWindow -ne $Window.Handle) {
            [void][WeChatBotNative]::SetForegroundWindow($previousWindow)
        }
    }
}

$sessionSignatures = @{}
$lastSentByContact = @{}
$contactReplyTimes = @{}
$globalReplyTimes = New-Object System.Collections.ArrayList

function Test-RateLimit {
    param([string]$Contact)
    $now = Get-Date

    $freshGlobal = @($globalReplyTimes | Where-Object { ($now - $_).TotalMinutes -lt 1 })
    $globalReplyTimes.Clear()
    foreach ($time in $freshGlobal) { [void]$globalReplyTimes.Add($time) }
    if ($globalReplyTimes.Count -ge [int]$Config.safety.max_replies_per_minute) { return $false }

    if (-not $contactReplyTimes.ContainsKey($Contact)) {
        $contactReplyTimes[$Contact] = New-Object System.Collections.ArrayList
    }
    $list = $contactReplyTimes[$Contact]
    $freshContact = @($list | Where-Object { ($now - $_).TotalHours -lt 1 })
    $list.Clear()
    foreach ($time in $freshContact) { [void]$list.Add($time) }
    if ($list.Count -ge [int]$Config.safety.max_replies_per_contact_per_hour) { return $false }
    return $true
}

function Add-ReplyTimestamp {
    param([string]$Contact)
    $now = Get-Date
    [void]$globalReplyTimes.Add($now)
    if (-not $contactReplyTimes.ContainsKey($Contact)) {
        $contactReplyTimes[$Contact] = New-Object System.Collections.ArrayList
    }
    [void]$contactReplyTimes[$Contact].Add($now)
}

function Process-ChangedSession {
    param($Window, [string]$Contact, $SessionElement = $null)
    $token = Get-ContactToken $Contact

    if (-not (Test-ContactAllowed $Contact)) {
        Write-BotLog "skip" "contact=$token reason=not-allowed"
        return
    }
    if (-not (Test-RateLimit $Contact)) {
        Write-BotLog "skip" "contact=$token reason=rate-limit"
        return
    }
    if (-not (Select-Session $Window.Root $Contact $SessionElement)) {
        Write-BotLog "warn" "contact=$token reason=session-select-failed"
        return
    }
    if (-not (Wait-ForChatName $Window.Root $Contact)) {
        $clicked = Click-SessionElement $Window $SessionElement
        if (-not $clicked -or -not (Wait-ForChatName $Window.Root $Contact)) {
            # A UI Automation element can become stale when an unread session
            # moves to the top. Resolve it once more and use a real click.
            $retryElement = Find-ByAutomationId $Window.Root ("session_item_" + $Contact)
            $clicked = Click-SessionElement $Window $retryElement
            if (-not $clicked -or -not (Wait-ForChatName $Window.Root $Contact)) {
                Write-BotLog "warn" "contact=$token reason=chat-title-mismatch-after-click"
                return
            }
        }
    }

    $singleView = Find-ByClassName $Window.Root "mmui::ChatTitleBarChatSingleView"
    $isVisibleSingleChat = ($null -ne $singleView -and -not $singleView.Current.IsOffscreen)
    if (-not [bool]$Config.wechat.include_groups -and -not $isVisibleSingleChat) {
        Write-BotLog "skip" "contact=$token reason=group-or-unsupported-chat"
        return
    }

    $snapshot = Get-ChatSnapshot $Window.Root
    if ($null -eq $snapshot) {
        Write-BotLog "skip" "contact=$token reason=no-message"
        return
    }
    if (-not $snapshot.IsText) {
        Write-BotLog "skip" "contact=$token reason=non-text class=$($snapshot.MessageClass)"
        return
    }
    if ([string]::IsNullOrWhiteSpace($snapshot.Text) -or $snapshot.Text.Length -gt [int]$Config.wechat.max_input_chars) {
        Write-BotLog "skip" "contact=$token reason=invalid-message-length length=$($snapshot.Text.Length)"
        return
    }
    if ($lastSentByContact.ContainsKey($Contact) -and $lastSentByContact[$Contact] -eq $snapshot.Text) {
        Write-BotLog "skip" "contact=$token reason=own-last-reply"
        return
    }

    $reply = ""
    if (Test-SensitiveMessage $snapshot.Text) {
        $reply = [string]$Config.safety.sensitive_fallback_reply
        Write-BotLog "safe" "contact=$token action=sensitive-fallback input_length=$($snapshot.Text.Length)"
    }
    else {
        try {
            $reply = Invoke-AiReply $Contact $snapshot.Context
        }
        catch {
            Write-BotLog "error" "contact=$token action=ai-failed detail=$($_.Exception.Message)"
            return
        }
    }

    if ([string]$reply -eq "[[NO_REPLY]]") {
        Write-BotLog "skip" "contact=$token reason=persona-no-reply"
        return
    }

    $latest = Get-ChatSnapshot $Window.Root
    if ($null -eq $latest -or -not $latest.IsText -or $latest.Text -ne $snapshot.Text) {
        Write-BotLog "skip" "contact=$token reason=newer-message-arrived"
        return
    }

    if ([bool]$Config.safety.dry_run) {
        Write-BotLog "dryrun" "contact=$token input_length=$($snapshot.Text.Length) reply_length=$($reply.Length)"
        return
    }

    $sendResult = Send-WeChatText $Window $reply
    if ($sendResult -eq "sent") {
        $lastSentByContact[$Contact] = $reply
        Add-ReplyTimestamp $Contact
        Write-BotLog "sent" "contact=$token input_length=$($snapshot.Text.Length) reply_length=$($reply.Length)"
    }
    else {
        Write-BotLog "skip" "contact=$token reason=$sendResult"
    }
}

if ($TestAI) {
    Write-BotLog "info" "testing AI provider=$($Config.ai.provider) model=$($Config.ai.model) mode=$($Config.ai.api_mode)"
    try {
        $testReply = Invoke-AiReply "local-self-test" @("Hello. Reply with a short greeting in Chinese.")
        if ($testReply -notmatch '[\u4E00-\u9FFF]') {
            throw "AI reply did not contain readable Chinese; check UTF-8 decoding"
        }
        Write-BotLog "aitest" "PASS reply_length=$($testReply.Length)"
        exit 0
    }
    catch {
        Write-BotLog "aitest" "FAIL detail=$($_.Exception.Message)"
        exit 1
    }
}

Write-BotLog "info" "starting dry_run=$([bool]$Config.safety.dry_run) scope=$($Config.wechat.reply_scope) groups=$([bool]$Config.wechat.include_groups)"
Write-BotLog "info" "privacy: message content is not written to logs"

$window = $null
$restoreRequested = $false
while ($null -eq $window) {
    if (Test-Path -LiteralPath $StopFile) {
        Write-BotLog "info" "stop requested before startup"
        exit 0
    }
    $window = Get-WeChatRoot
    if ($null -eq $window) {
        if (-not $restoreRequested) {
            Request-WeChatMainWindow
            $restoreRequested = $true
        }
        Write-BotLog "wait" "WeChat main window not found; retrying"
        Start-Sleep -Seconds 2
    }
}

if (-not [string]::IsNullOrWhiteSpace($TestSelectContact)) {
    $testElement = Find-ByAutomationId $window.Root ("session_item_" + $TestSelectContact)
    $clicked = Click-SessionElement $window $testElement
    $matched = ($clicked -and (Wait-ForChatName $window.Root $TestSelectContact))
    Write-BotLog "selftest" "session_click=$clicked title_match=$matched"
    [void](Restore-NeutralChat $window)
    if ($matched) { exit 0 } else { exit 1 }
}

if ([bool]$Config.wechat.restore_neutral_chat) {
    $neutralReady = Restore-NeutralChat $window
    Write-BotLog "info" "neutral_chat_ready=$neutralReady"
}
$baseline = Get-Sessions $window.Root
foreach ($session in $baseline) {
    $sessionSignatures[$session.Key] = $session.Signature
}
Write-BotLog "ready" "baseline_sessions=$($baseline.Count); waiting for new messages"

if ($SelfTest) {
    $input = Find-ByAutomationId $window.Root "chat_input_field"
    $sessionList = Find-ByAutomationId $window.Root "session_list"
    $messageList = Find-ByAutomationId $window.Root "chat_message_list"
    if ($null -eq $sessionList) {
        throw "Self-test failed: session list was not found"
    }
    Write-BotLog "selftest" "window=ok sessions=$($baseline.Count) session_list=ok input_present=$($null -ne $input) message_list_present=$($null -ne $messageList)"
    Write-BotLog "selftest" "PASS; no message was read or sent"
    exit 0
}

while (-not (Test-Path -LiteralPath $StopFile)) {
    try {
        if (-not [WeChatBotNative]::IsWindow($window.Handle)) {
            $window = Get-WeChatRoot
            if ($null -eq $window) {
                Start-Sleep -Seconds 2
                continue
            }
        }

        $sessions = Get-Sessions $window.Root
        foreach ($session in $sessions) {
            if (-not $sessionSignatures.ContainsKey($session.Key)) {
                $sessionSignatures[$session.Key] = $session.Signature
                if (-not [bool]$Config.wechat.require_unread_label -or $session.HasUnreadLabel) {
                    Process-ChangedSession $window $session.Contact $session.Element
                    [void](Restore-NeutralChat $window)
                }
                continue
            }
            if ($sessionSignatures[$session.Key] -eq $session.Signature) { continue }

            $sessionSignatures[$session.Key] = $session.Signature
            if (Test-ContactAllowed $session.Contact) {
                Write-BotLog "detect" "contact=$(Get-ContactToken $session.Contact) unread=$($session.HasUnreadLabel)"
            }
            if ([bool]$Config.wechat.require_unread_label -and -not $session.HasUnreadLabel) {
                continue
            }
            Process-ChangedSession $window $session.Contact $session.Element
            [void](Restore-NeutralChat $window)
        }
    }
    catch {
        Write-BotLog "error" "poll-loop detail=$($_.Exception.Message)"
        Start-Sleep -Seconds 1
        $window = Get-WeChatRoot
    }

    Start-Sleep -Milliseconds ([int]$Config.wechat.poll_interval_ms)
}

Write-BotLog "info" "stop requested; exiting"
