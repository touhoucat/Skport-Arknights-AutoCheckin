# Skport-Arknights-AutoCheckin ( Windows / Linux / macOS )

# ── Settings ───────────────────────────────────────────
$SK_OAUTH_CRED_KEY = "AAbbCC99Sk0aUuH11XXCcED8KkYykkee" # your skport SK_OAUTH_CRED_KEY in cookie
$uid = "12345678"                                       # your Arknights game ID
$server = "2"                                           # Asia=2 / Americas=3 / Europe=3
$language = "zh_Hant"                                   # english=en / 繁體中文=zh_Hant / 简体中文=zh_Hans / 日本語=ja / 한국어=ko

$telegram_notify = $false # Set to $true to enable
$myTelegramID = ""
$telegramBotToken = ""

$BrowserChoice = "auto" # auto / chrome / edge / <absolute path>
# ──────────────────────────────────────────────────────

$Watch = [System.Diagnostics.Stopwatch]::StartNew()
$script:LastStep = 0.0

# ── Helpers ────────────────────────────────────────────
function Write-StepTime ([string]$Message, [string]$Indent = "") {
    $now = $Watch.Elapsed.TotalSeconds
    Write-Host ("{0}⏱️ {1}: {2:0.##}s (+{3:0.##}s)" -f $Indent, $Message, $now, ($now - $script:LastStep)) -ForegroundColor DarkGray
    $script:LastStep = $now
}

function Hide-Secret ([string]$s) {
    if ($s.Length -gt 8) { "$($s.Substring(0,4))...$($s.Substring($s.Length - 4))" } else { "****" }
}

function Find-Browser ($Choice) {
    if ($Choice -notin "auto", "chrome", "edge") { return $Choice }
    $names = @(); $paths = @()
    if ($Choice -ne "edge") {
        $names += "chrome", "google-chrome", "google-chrome-stable", "chromium", "chromium-browser"
        $paths += "C:\Program Files\Google\Chrome\Application\chrome.exe",
                  "C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
                  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    }
    if ($Choice -ne "chrome") {
        $names += "msedge", "microsoft-edge", "microsoft-edge-stable"
        $paths += "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe",
                  "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge"
    }
    $cmd = Get-Command $names -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    $paths | Where-Object { Test-Path $_ } | Select-Object -First 1
}

# ── Token (Chrome DevTools Protocol) ───────────────────
function Send-Cdp ($Ws, [int]$Id, [string]$Method, $Params = @{}) {
    $bytes = [Text.Encoding]::UTF8.GetBytes((@{ id = $Id; method = $Method; params = $Params } | ConvertTo-Json -Compress))
    $Ws.SendAsync([ArraySegment[byte]]::new($bytes), 'Text', $true, [Threading.CancellationToken]::None).Wait()
}

# Read messages until one matches $Pattern; returns $null on timeout.
function Wait-Cdp ($Ws, [string]$Pattern, [int]$Seconds) {
    $msg = [IO.MemoryStream]::new()
    $end = [DateTime]::UtcNow.AddSeconds($Seconds)
    while (($left = ($end - [DateTime]::UtcNow).TotalMilliseconds) -gt 0) {
        # Only one receive may be pending at a time, so keep it across calls
        if (!$script:rx) { $script:rx = $Ws.ReceiveAsync([ArraySegment[byte]]::new($script:buf), [Threading.CancellationToken]::None) }
        if (!$script:rx.Wait([int]$left + 1)) { break }
        $r = $script:rx.Result; $script:rx = $null
        $msg.Write($script:buf, 0, $r.Count)
        if ($r.EndOfMessage) {
            $text = [Text.Encoding]::UTF8.GetString($msg.ToArray()); $msg.SetLength(0)
            if ($text -match $Pattern) { return $text }
        }
    }
}

function Get-SkToken ([string]$OAuthKey) {
    $exe = Find-Browser $BrowserChoice
    if (!$exe -or !(Test-Path $exe)) { throw "Browser not found." }
    Write-Host "│  🌐 $(if ($exe -match 'edge') { 'Edge' } else { 'Chrome/Chromium' })" -ForegroundColor Cyan

    $port = Get-Random -Minimum 9000 -Maximum 9999
    $profileDir = Join-Path ([IO.Path]::GetTempPath()) "CDP_Skport_$port"
    $proc = $null; $ws = $null; $token = $null
    try {
        Remove-Item $profileDir -Recurse -Force -ErrorAction SilentlyContinue
        $psi = [Diagnostics.ProcessStartInfo]::new($exe, "--headless=new --remote-debugging-port=$port --user-data-dir=`"$profileDir`" --no-sandbox --disable-gpu --disable-dev-shm-usage --mute-audio")
        $psi.CreateNoWindow = $true
        $psi.UseShellExecute = $false
        $psi.RedirectStandardError = $true
        $proc = [Diagnostics.Process]::Start($psi)
        $null = $proc.StandardError.ReadToEndAsync()   # drain browser noise
        Write-StepTime "Browser launched" "│  "

        $wsUrl = $null
        for ($i = 0; $i -lt 240 -and !$wsUrl; $i++) {
            Start-Sleep -Milliseconds 250
            try {
                $targets = Invoke-RestMethod "http://127.0.0.1:$port/json" -TimeoutSec 5
                $wsUrl = ($targets | Where-Object type -eq "page" | Select-Object -First 1).webSocketDebuggerUrl
            } catch {}
        }
        if (!$wsUrl) { throw "Timeout: CDP unavailable." }
        Write-StepTime "CDP ready" "│  "

        $script:buf = [byte[]]::new(8192); $script:rx = $null
        $ws = [Net.WebSockets.ClientWebSocket]::new()
        $ws.ConnectAsync([uri]$wsUrl, [Threading.CancellationToken]::None).Wait()
        Send-Cdp $ws 1 "Network.setCookie" @{ name = "SK_OAUTH_CRED_KEY"; value = $OAuthKey; domain = ".skport.com"; path = "/" }
        Send-Cdp $ws 2 "Page.enable"
        $null = Wait-Cdp $ws '"id":2\b' 10   # enable first, or a fast page load is missed
        Send-Cdp $ws 3 "Page.navigate" @{ url = "https://game.skport.com/arknights/sign-in?header=0&hg_media=skport" }
        $null = Wait-Cdp $ws '"method":"Page\.loadEventFired"' 60
        Start-Sleep -Seconds 2
        Write-StepTime "Page loaded" "│  "

        # Poll localStorage until the token shows up
        $query = @{ expression = "localStorage.getItem('SK_TOKEN_CACHE_KEY')"; returnByValue = $true }
        $end = [DateTime]::UtcNow.AddSeconds(90)
        for ($id = 100; !$token -and [DateTime]::UtcNow -lt $end; $id++) {
            Send-Cdp $ws $id "Runtime.evaluate" $query
            $reply = Wait-Cdp $ws "`"id`":$id\b" 30
            if ($reply) { $token = ($reply | ConvertFrom-Json).result.result.value }
            if (!$token) { Start-Sleep -Milliseconds 250 }
        }
    }
    finally {
        if ($ws) { $ws.Dispose() }
        if ($proc) {
            try { $proc.Kill($true) } catch { try { $proc.Kill() } catch {} }
            $null = $proc.WaitForExit(5000); $proc.Dispose()
        }
        Remove-Item $profileDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (!$token) { throw "Token not found." }
    $token
}

# ── Attendance ─────────────────────────────────────────
function Get-Hex ($Algorithm, [string]$Text) {
    try { [BitConverter]::ToString($Algorithm.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))).Replace("-", "").ToLower() }
    finally { $Algorithm.Dispose() }
}

function Invoke-Attendance ($Uid, $Key, $Token) {
    $ts = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds().ToString()
    $body = "{`"uid`":`"$Uid`"}"
    $sigHeader = [ordered]@{ platform = '3'; timestamp = $ts; dId = ""; vName = '1.0.0' } | ConvertTo-Json -Compress
    $hmac = Get-Hex ([Security.Cryptography.HMACSHA256]::new([Text.Encoding]::UTF8.GetBytes($Token))) "/api/v1/game/attendance$body$ts$sigHeader"
    $headers = @{
        'Accept' = '*/*'
        'Accept-Encoding' = 'gzip, deflate, br'
        'Content-Type' = 'application/json'
        'User-Agent' = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36'
        'Referer' = 'https://game.skport.com/'
        'Origin' = 'https://game.skport.com'
        'Sec-Fetch-Dest' = 'empty'
        'Sec-Fetch-Mode' = 'cors'
        'Sec-Fetch-Site' = 'same-site'
        'platform' = '3'
        'vName' = '1.0.0'
        'timestamp' = $ts
        'cred' = $Key
        'sk-game-role' = "3_$($Uid)_$server"
        'sk-language' = $language
        'sign' = Get-Hex ([Security.Cryptography.MD5]::Create()) $hmac
    }

    try {
        $resp = Invoke-RestMethod "https://zonai.skport.com/api/v1/game/attendance" -Method Post -Headers $headers -Body $body -TimeoutSec 60
        $ok = "$($resp.code)" -eq "0"
        $msg = if ("$($resp.code)" -eq "10000") { "Token expired after refresh!" } elseif ($resp.message) { $resp.message } elseif ($resp.msg) { $resp.msg } else { "OK" }
    }
    catch {
        $ok = $false; $msg = $_.Exception.Message; $resp = $null
        try { $resp = $_.ErrorDetails.Message | ConvertFrom-Json } catch {}
        if ($resp.message) { $msg = $resp.message }
    }
    # Show the code only when there is one and it is not 0
    $code = "$($resp.code)"
    if ($code -notin "", "0") { $msg = "$msg (Code=$code)" }
    @{ OK = $ok; Code = $code; Message = $msg }
}

# ── Telegram ───────────────────────────────────────────
function Get-TelegramCredentials {
    if (!$telegramBotToken -or !$myTelegramID) { return }
    try {
        $chat = (Invoke-RestMethod "https://api.telegram.org/bot$telegramBotToken/getChat?chat_id=$myTelegramID" -TimeoutSec 60).result
        $pinned = if ($chat.pinned_message.text) { $chat.pinned_message.text } else { $chat.pinned_message.caption }
        foreach ($m in [regex]::Matches("$pinned`n$($chat.description)", '(?i)UID[:\uFF1A]\s*(\d{8})[\s,\uFF0C]*KEY[:\uFF1A]\s*([a-z0-9]{32})')) {
            [PSCustomObject]@{ UID = $m.Groups[1].Value; Key = $m.Groups[2].Value }
        }
    }
    catch { Write-Host "⚠️ Telegram fetch failed: $($_.Exception.Message)" -ForegroundColor Yellow }
}

# ══ Main ════════════════════════════════════════════════
Write-Host "╔══════════════════════════════╗`n║   Skport Auto Sign-in Bot    ║`n╚══════════════════════════════╝" -ForegroundColor DarkCyan

$accounts = @()
if ($uid -and $SK_OAUTH_CRED_KEY) { $accounts += [PSCustomObject]@{ UID = $uid; Key = $SK_OAUTH_CRED_KEY } }
if ($telegram_notify) {
    $fetched = @(Get-TelegramCredentials)
    if ($fetched) { Write-Host "✅ Telegram credentials found ($($fetched.Count) accounts)" -ForegroundColor Gray }
    Write-StepTime "Telegram credentials fetched"
    $accounts += $fetched
}
# One entry per UID, the last one wins
$accounts = @($accounts | Group-Object UID | ForEach-Object { $_.Group[-1] })

$results = @()
foreach ($acc in $accounts) {
    Write-Host "┌─ 🤖 UID: $($acc.UID) (OAuthKey: $(Hide-Secret $acc.Key))" -ForegroundColor DarkCyan
    try {
        $token = Get-SkToken $acc.Key
        Write-Host "│  🔑 $(Hide-Secret $token)" -ForegroundColor DarkYellow
        $r = Invoke-Attendance $acc.UID $acc.Key $token
        Write-StepTime "Attendance API called" "│  "
    }
    catch { $r = @{ OK = $false; Message = $_.Exception.Message } }

    $line = "$(if ($r.OK) { '✅' } else { '❌' }) [$($acc.UID)]: $($r.Message)"
    Write-Host "└─ $line" -ForegroundColor $(if ($r.OK) { "Green" } else { "Red" })
    # "Already signed in" (10001) is not sent to Telegram
    if ($r.Code -ne "10001") { $results += $line }
}

if ($telegram_notify -and $telegramBotToken -and $myTelegramID -and $results) {
    $text = [Net.WebUtility]::HtmlEncode($results -join "`n")
    $json = @{ chat_id = $myTelegramID; text = "<b>Skport_Arknights_AutoCheckin:</b>`n$text"; parse_mode = "HTML" } | ConvertTo-Json -Compress
    try {
        $null = Invoke-RestMethod "https://api.telegram.org/bot$telegramBotToken/sendMessage" -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($json)) -ContentType "application/json; charset=utf-8" -TimeoutSec 30
        Write-StepTime "Telegram notification sent"
    }
    catch { Write-Host "⚠️ Telegram send failed: $($_.Exception.Message)" -ForegroundColor Yellow }
}

Write-Host ("⏱️ Done: {0:0.#}s" -f $Watch.Elapsed.TotalSeconds) -ForegroundColor DarkGray
