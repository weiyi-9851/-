param([string]$ConfigPath = "")

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path (Split-Path -Parent $PSScriptRoot) "config.json"
}
$config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WeChatInspectNative {
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr FindWindow(string className, string windowName);
}
'@

function Find-ByAutomationId($root, [string]$id) {
    $condition = New-Object Windows.Automation.PropertyCondition(
        [Windows.Automation.AutomationElement]::AutomationIdProperty, $id)
    return $root.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
}

function Get-SafeName([string]$name, [string]$contact) {
    if ([string]::IsNullOrWhiteSpace($name)) { return "<empty>" }
    if ($name -eq $contact) { return "<contact>" }
    if ($name -match '(未读|新消息|条消息|消息未读|^\d+$)') { return "<unread-candidate:$name>" }
    if ($name -match [string]$config.wechat.time_label_regex) { return "<time>" }
    return "<text:length=$($name.Length)>"
}

function Get-NameShape([string]$name, [string]$contact) {
    if ([string]::IsNullOrEmpty($name)) { return "<empty>" }
    $value = $name.Replace($contact, "<contact>")
    $builder = New-Object Text.StringBuilder
    foreach ($character in $value.ToCharArray()) {
        $code = [int][char]$character
        if ($code -eq 13) { [void]$builder.Append("<CR>"); continue }
        if ($code -eq 10) { [void]$builder.Append("<LF>"); continue }
        if ([char]::IsWhiteSpace($character)) { [void]$builder.Append("·"); continue }
        if ([char]::IsDigit($character)) { [void]$builder.Append("#"); continue }
        if (($code -ge 0x4E00 -and $code -le 0x9FFF) -or [char]::IsLetter($character)) {
            [void]$builder.Append("字")
            continue
        }
        [void]$builder.Append($character)
    }
    return $builder.ToString()
}

$handle = [WeChatInspectNative]::FindWindow("Qt51514QWindowIcon", [string]$config.wechat.window_title)
if ($handle -eq [IntPtr]::Zero) { throw "WeChat main window was not found" }
$root = [Windows.Automation.AutomationElement]::FromHandle($handle)
$sessionList = Find-ByAutomationId $root "session_list"
if ($null -eq $sessionList) { throw "session_list was not found" }
$sessionCondition = New-Object Windows.Automation.PropertyCondition(
    [Windows.Automation.AutomationElement]::ClassNameProperty, "mmui::ChatSessionCell")
$allSessionItems = $sessionList.FindAll([Windows.Automation.TreeScope]::Descendants, $sessionCondition)

foreach ($contact in @($config.wechat.allow_list)) {
    $matchingItems = New-Object Collections.ArrayList
    for ($matchIndex = 0; $matchIndex -lt $allSessionItems.Count; $matchIndex++) {
        $candidate = $allSessionItems.Item($matchIndex)
        if ($candidate.Current.AutomationId -eq ("session_item_" + $contact)) {
            [void]$matchingItems.Add($candidate)
        }
    }
    if ($matchingItems.Count -eq 0) {
        Write-Output "SESSION contact=$contact found=false"
        continue
    }
    Write-Output "SESSION contact=$contact matches=$($matchingItems.Count)"
    for ($matchIndex = 0; $matchIndex -lt $matchingItems.Count; $matchIndex++) {
        $item = $matchingItems.Item($matchIndex)
        $itemRect = $item.Current.BoundingRectangle
        Write-Output ("  CELL index={0} offscreen={1} unread={2} y={3:N0} h={4:N0} name={5} shape={6} status={7} help={8}" -f `
            $matchIndex, $item.Current.IsOffscreen, ($item.Current.Name -match [string]$config.wechat.unread_label_regex), $itemRect.Y, $itemRect.Height,
            (Get-SafeName $item.Current.Name $contact), (Get-NameShape $item.Current.Name $contact),
            (Get-NameShape $item.Current.ItemStatus $contact), (Get-NameShape $item.Current.HelpText $contact))
    }
}

$messageList = Find-ByAutomationId $root "chat_message_list"
if ($null -ne $messageList) {
    $listRect = $messageList.Current.BoundingRectangle
    Write-Output ("MESSAGE_LIST x={0:N0} w={1:N0}" -f $listRect.X, $listRect.Width)
    $items = $messageList.FindAll([Windows.Automation.TreeScope]::Children, [Windows.Automation.Condition]::TrueCondition)
    $start = [Math]::Max(0, $items.Count - 5)
    for ($i = $start; $i -lt $items.Count; $i++) {
        $item = $items.Item($i)
        $rect = $item.Current.BoundingRectangle
        Write-Output ("  MESSAGE class={0} x={1:N0} w={2:N0} name=<text:length={3}>" -f `
            $item.Current.ClassName, $rect.X, $rect.Width, $item.Current.Name.Length)
        $descendants = $item.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition)
        for ($j = 0; $j -lt $descendants.Count; $j++) {
            $child = $descendants.Item($j)
            $childRect = $child.Current.BoundingRectangle
            Write-Output ("    PART class={0} id={1} type={2} x={3:N0} w={4:N0} name=<text:length={5}>" -f `
                $child.Current.ClassName, $child.Current.AutomationId, $child.Current.ControlType.ProgrammaticName,
                $childRect.X, $childRect.Width, $child.Current.Name.Length)
        }
    }
}
