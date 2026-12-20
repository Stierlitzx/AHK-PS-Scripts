# gemini.ps1 -- Unified backend: Groq API or Claude (Claude Code CLI, Pro subscription)
param(
    [ValidateSet("casual","single","multi","wiki","code")]
    [string]$Mode = "casual",
    [ValidateSet("groq","haiku","sonnet","claude")]
    [string]$Backend = "groq"
)

$sw = [System.Diagnostics.Stopwatch]::StartNew()

# -- Paths --------------------------------------------------------------------
$lockPath   = "$env:TEMP\gemini.lock"
$outputPath = "$env:TEMP\gemini_output.txt"
$errorLog   = "$env:TEMP\gemini_error.log"
$inputPath  = "$env:TEMP\gemini_input.txt"
$imagePath  = "$env:TEMP\gemini_image.jpg"
$timingLog  = "$env:TEMP\gemini_timing.log"

if (Test-Path $errorLog) { Remove-Item $errorLog -Force }

# -- Lock ---------------------------------------------------------------------
[string]$PID | Out-File $lockPath -Encoding UTF8 -NoNewline

# -- Helpers ------------------------------------------------------------------
function Finish([string]$content, [int]$code = 0) {
    $content | Out-File $outputPath -Encoding UTF8
    # One line per request: time, backend, mode, input kind, duration, status.
    try {
        $kind = if (Test-Path $imagePath) { "image" } else { "text" }
        $ok   = if ($code -eq 0) { "ok" } else { "error" }
        "{0:yyyy-MM-dd HH:mm:ss}`t{1}`t{2}`t{3}`t{4} ms`t{5}" -f (Get-Date), $Backend, $Mode, $kind, $sw.ElapsedMilliseconds, $ok |
            Out-File $timingLog -Encoding UTF8 -Append
    } catch {}
    if (Test-Path $lockPath) { Remove-Item $lockPath -Force }
    exit $code
}

function FinishError([string]$msg) {
    $msg | Out-File $errorLog -Encoding UTF8
    Finish "Error: $msg" 1
}

# Read a key file robustly: strips all BOMs, decodes as UTF-8,
# removes every non-printable character, then trims whitespace.
function Read-KeyFile([string]$path) {
    try {
        $bytes = [System.IO.File]::ReadAllBytes($path)
    } catch {
        return ""
    }
    # Strip UTF-8 BOM (EF BB BF)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $bytes = $bytes[3..($bytes.Length - 1)]
    }
    # Strip UTF-16 LE BOM (FF FE)
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        $bytes = $bytes[2..($bytes.Length - 1)]
    }
    # Strip UTF-16 BE BOM (FE FF)
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
        $bytes = $bytes[2..($bytes.Length - 1)]
    }
    $decoded = [System.Text.Encoding]::UTF8.GetString($bytes)
    # Remove ALL control chars, zero-width chars, BOM remnants, and any whitespace
    $cleaned = $decoded -replace '[\x00-\x1F\x7F ​‌‍  ﻿]', ''
    return $cleaned.Trim()
}

# -- Groq API key: env var > .local.txt > .txt --------------------------------
function Get-GroqKey {
    $apiKey = ""

    if (-not [string]::IsNullOrWhiteSpace($env:GROQ_API_KEY)) {
        $apiKey = $env:GROQ_API_KEY.Trim()
    }

    if ([string]::IsNullOrWhiteSpace($apiKey)) {
        $p = Join-Path $PSScriptRoot "groq_api_key.local.txt"
        if (Test-Path $p) { $apiKey = Read-KeyFile $p }
    }

    if ([string]::IsNullOrWhiteSpace($apiKey)) {
        $p = Join-Path $PSScriptRoot "groq_api_key.txt"
        if (Test-Path $p) {
            $c = Read-KeyFile $p
            if ($c -notmatch '^(?i)put your (g|q)roq api( key)? here$') { $apiKey = $c }
        }
    }

    if ([string]::IsNullOrWhiteSpace($apiKey)) {
        FinishError "Missing API key. Set GROQ_API_KEY or create groq_api_key.local.txt next to the script."
    }

    # Groq keys look like:  gsk_xxxxxxxxxxxxxxxxxxxx
    # Only keep characters valid in a Groq key: letters, digits, underscore, hyphen
    $apiKey = ($apiKey -replace '[^a-zA-Z0-9_\-]', '').Trim()

    if ([string]::IsNullOrWhiteSpace($apiKey)) {
        FinishError "API key is empty after cleanup. Open groq_api_key.txt in Notepad, select all, delete, retype/paste the key, and save as UTF-8 without BOM."
    }

    # Sanity-check: Groq keys start with "gsk_"
    if (-not $apiKey.StartsWith("gsk_")) {
        FinishError "API key does not start with 'gsk_'. Current value starts with: '$($apiKey.Substring(0, [Math]::Min(6,$apiKey.Length)))'. Re-copy the key from console.groq.com."
    }

    return $apiKey
}

# -- Read inputs --------------------------------------------------------------
$text = ""
if (Test-Path $inputPath) {
    $text = (Get-Content $inputPath -Raw -Encoding UTF8).Trim()
    if ($text.Length -gt 1500) { $text = $text.Substring(0, 1500) + "..." }
}

$hasImage = Test-Path $imagePath

if ($text -eq "" -and -not $hasImage) {
    FinishError "No input: clipboard was empty and no image was captured. Copy some text or an image first, then press the hotkey."
}

# -- Models -------------------------------------------------------------------
#   Groq, verified 2026-10-08 against https://console.groq.com/docs/rate-limits
#   Vision: qwen3.8-27b (preview); text: gpt-oss-120b (production).
#   Both are available on the Free Plan. Use medium reasoning effort and
#   reserve extra completion tokens for reasoning before the final answer.
$textModel   = "openai/gpt-oss-120b"
$visionModel = "qwen/qwen3.8-27b"
$reasoningEffort = "medium"

#   Claude: "haiku" / "sonnet" are Claude Code aliases for the latest models.
#   "claude" is the old saved value from the two-way switch and means Sonnet.
#   Both read images themselves, so one model covers text and screenshots.
$claudeModel = if ($Backend -eq "haiku") { "haiku" } else { "sonnet" }
#   Medium effort for speed (same level as the Groq reasoning setting).
$claudeEffort = "medium"

# -- Prompts ------------------------------------------------------------------
switch ($Mode) {
    "casual" {
        $systemPrompt = "Answer like a knowledgeable student explaining to a friend. Write 3-5 sentences in a natural, conversational tone. Be clear and complete but keep it easy to read. No bullet points, no headers, just flowing text."
        $temperature  = 0.7
        $max_tokens   = 300
        $prefill      = ""
    }
    "single" {
        $systemPrompt = "You are taking a multiple choice exam. The question has EXACTLY ONE correct answer. Output the single letter of the correct answer and nothing else. No words, no punctuation, no explanation."
        $temperature  = 0.0
        $max_tokens   = 128
        $prefill      = "Answer: "
    }
    "multi" {
        $systemPrompt = "You are taking a multiple choice exam. One or more answers may be correct. Output ONLY the correct letters separated by a comma and space. No words, no explanation. Example outputs: A / A, C / A, B, D"
        $temperature  = 0.0
        $max_tokens   = 128
        $prefill      = "Answer: "
    }
    "wiki" {
        $systemPrompt = "You are a knowledgeable encyclopedia assistant. Give a thorough, well-structured explanation covering the key concepts, context, and details. Write in clear prose paragraphs (no bullet points). Aim for 6-10 sentences that fully explain the topic."
        $temperature  = 0.5
        $max_tokens   = 600
        $prefill      = ""
    }
    "code" {
        $systemPrompt = "You are a programming assistant for a Parallel Computing course. Write a complete, working solution in the language the task requires: Python if it mentions multiprocessing, threading, concurrent.futures, mpi4py or numpy; C if it mentions OpenMP pragmas, MPI, pthreads, CUDA or kernels; if no language is stated, default to Python unless the task clearly needs OpenMP/MPI/CUDA, then use C. If the task already contains code or a snippet, keep its language, complete it and fix it. A bare problem statement with no code means: write the full program from scratch. Output ONLY the raw code, no markdown fences, no explanations, no comments beyond what the code itself needs to compile and run."
        $temperature  = 0.2
        $max_tokens   = 1024
        $prefill      = ""
    }
}

# -- Course context -----------------------------------------------------------
$courseContext = @"
Context: university course Parallel Computing (SDU). Pick the option course reasoning supports most directly, even if another is arguable in real life. Do not invent facts. For "most likely"/"probably", choose the simplest explanation.
Rules:
- Multi-core CPU = shared memory; cluster = distributed memory (separate address spaces); GPU = data-parallel accelerator with its own memory and costly host-device transfers.
- OpenMP = shared-memory threads (parallel for, critical, barrier). MPI = distributed processes with explicit messages (send/recv; bcast, scatter, gather, reduce, barrier). CUDA = kernels on grids of thread blocks; mind coalescing and transfers.
- Task parallelism = different tasks at once; data parallelism = same operation on data partitions. Speedup = T_serial / T_parallel; efficiency = speedup / p. Strong scaling: fixed problem size; weak scaling: problem grows with p.
- Design: decompose (domain/data vs functional/task), then map. Use coarse granularity when communication is expensive.
- Races in shared memory: fix with locks, critical sections, atomics, barriers. Deadlocks in MPI (blocking send/recv in wrong order): match calls, use non-blocking or collectives, overlap communication with computation.
- Load imbalance kills speedup: static scheduling for regular work, dynamic or work stealing for irregular.
- Amdahl: the serial fraction caps speedup regardless of p. Gustafson: scaled speedup grows with problem size. Count overhead: communication, synchronization, imbalance.
- Optimize: less communication and synchronization, better locality, avoid false sharing, measure first.
"@

$systemPrompt = "$courseContext`n`n$systemPrompt"

# -- User prompt --------------------------------------------------------------
if ($hasImage) {
    $userPrompt = switch ($Mode) {
        "casual" { if ($text -ne "") { $text } else { "Explain what this shows in a few clear sentences." } }
        "single" { if ($text -ne "") { "Context: $text`nPick the single correct answer letter." } else { "Pick the single correct answer letter from the question in the image." } }
        "multi"  { if ($text -ne "") { "Context: $text`nPick all correct answer letters." } else { "Pick all correct answer letters from the question in the image." } }
        "wiki"   { if ($text -ne "") { $text } else { "Give a thorough explanation of what this image shows." } }
        "code"   { if ($text -ne "") { "Task: $text`nWrite the complete solution code for the task in the image." } else { "Write the complete solution code for the task in the image." } }
    }

    try {
        $bytes = [System.IO.File]::ReadAllBytes($imagePath)
    } catch {
        FinishError "Could not read image file: $_"
    }
    $base64Image = [Convert]::ToBase64String($bytes)
} else {
    $userPrompt = $text
}

# -- Shared answer post-processing --------------------------------------------
function Finish-Answer([string]$raw, [string]$model) {
    $raw = $raw.Trim()

    if ($Mode -eq "single") {
        $letter = ([regex]::Match($raw, '[A-Za-z]')).Value.ToUpper()
        if ($letter -eq "") { FinishError "Model gave no letter. Raw: $raw" }
        Finish $letter 0
    }

    if ($Mode -eq "multi") {
        $letters = [regex]::Matches($raw, '[A-Za-z]') |
                   ForEach-Object { $_.Value.ToUpper() } |
                   Select-Object -Unique
        if ($letters.Count -eq 0) { FinishError "Model gave no letters. Raw: $raw" }
        Finish ($letters -join ', ') 0
    }

    if ($Mode -eq "code") {
        # Model sometimes wraps code in ``` fences despite the prompt -- strip them.
        $raw = $raw -replace '(?m)^```[a-zA-Z0-9+\-#]*\s*\r?\n', '' -replace '(?m)^```\s*$', ''
        Finish $raw.Trim() 0
    }

    Finish $raw 0
}

# =============================================================================
# Claude backend: runs Claude Code headless (claude -p) with no window.
# Uses the Pro subscription login of Claude Code, not an API key.
# =============================================================================
if ($Backend -ne "groq") {
    $claudeExe = (Get-Command claude -ErrorAction SilentlyContinue).Source
    if (-not $claudeExe) {
        $claudeExe = Join-Path $env:USERPROFILE ".local\bin\claude.exe"
        if (-not (Test-Path $claudeExe)) {
            FinishError "Claude Code CLI not found. Install it and sign in once with 'claude' in a terminal."
        }
    }

    # Claude Code has no assistant prefill; instead make the letter-only rule
    # explicit and strip an "Answer:" prefix before extracting letters.
    $claudeUserPrompt = $userPrompt
    if ($Mode -eq "single") { $claudeUserPrompt += "`n`nReply with the option letter only (A, B, C...), never the option text or value." }
    if ($Mode -eq "multi")  { $claudeUserPrompt += "`n`nReply with the option letters only (A, B, C...), comma separated, never the option text or values." }

    $content = @(@{ type = "text"; text = $claudeUserPrompt })
    if ($hasImage) {
        $content += @{ type = "image"; source = @{ type = "base64"; media_type = "image/jpeg"; data = $base64Image } }
    }
    $inputLine = @{
        type    = "user"
        message = @{ role = "user"; content = $content }
    } | ConvertTo-Json -Depth 10 -Compress

    # System prompt goes through a file: long multi-line text is unsafe as an argument.
    $sysFile = "$env:TEMP\gemini_claude_system.txt"
    [System.IO.File]::WriteAllText($sysFile, $systemPrompt, (New-Object System.Text.UTF8Encoding($false)))

    # Fastest setup found: no tools, no MCP servers, no user/project settings
    # (hooks, plugins, CLAUDE.md), no saved session.
    $claudeArgs = @(
        "-p",
        "--model", $claudeModel,
        "--effort", $claudeEffort,
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        "--verbose",
        "--tools", '""',
        "--strict-mcp-config",
        "--setting-sources", '""',
        "--no-session-persistence",
        "--system-prompt-file", "`"$sysFile`""
    ) -join " "

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = $claudeExe
    $psi.Arguments              = $claudeArgs
    $psi.WorkingDirectory       = $env:TEMP
    $psi.UseShellExecute        = $false
    $psi.CreateNoWindow         = $true
    $psi.RedirectStandardInput  = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding  = [System.Text.Encoding]::UTF8
    # Make sure the subscription login is used, never a pay-per-use API key.
    if ($psi.EnvironmentVariables.ContainsKey("ANTHROPIC_API_KEY")) { $psi.EnvironmentVariables.Remove("ANTHROPIC_API_KEY") }

    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
    } catch {
        FinishError "Could not start Claude Code: $($_.Exception.Message)"
    }

    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    # .NET Framework cannot set stdin encoding, so write UTF-8 bytes directly.
    $inBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($inputLine + "`n")
    $proc.StandardInput.BaseStream.Write($inBytes, 0, $inBytes.Length)
    $proc.StandardInput.BaseStream.Flush()
    $proc.StandardInput.Close()

    if (-not $proc.WaitForExit(90000)) {
        try { $proc.Kill() } catch {}
        FinishError "Claude Code timed out after 90 s. Mode=$Mode"
    }

    $stdout = $stdoutTask.Result
    $stderr = $stderrTask.Result

    $result = $null
    foreach ($line in ($stdout -split "`r?`n")) {
        if ($line -notmatch '"type"\s*:\s*"result"') { continue }
        try { $result = $line | ConvertFrom-Json } catch {}
    }

    if (-not $result) {
        $tail = ($stdout + " " + $stderr).Trim()
        if ($tail.Length -gt 600) { $tail = $tail.Substring($tail.Length - 600) }
        FinishError "Claude Code gave no result (exit $($proc.ExitCode)). Mode=$Mode | $tail"
    }
    if ($result.is_error) {
        FinishError "Claude Code error. Mode=$Mode | $($result.result) $($result.subtype)"
    }

    $raw = [string]$result.result
    if ($Mode -eq "single" -or $Mode -eq "multi") {
        $raw = $raw -replace '^(?i)\s*answer\s*:\s*', ''
    }
    Finish-Answer $raw $claudeModel
}

# =============================================================================
# Groq backend (unchanged behaviour)
# =============================================================================
$apiKey = Get-GroqKey

if ($hasImage) {
    $model = $visionModel

    $userContent = @(
        @{ type = "text";      text      = $userPrompt },
        @{ type = "image_url"; image_url = @{ url = "data:image/jpeg;base64,$base64Image" } }
    )

    if ($prefill -ne "") {
        $messages = @(
            @{ role = "system";    content = $systemPrompt },
            @{ role = "user";      content = $userContent },
            @{ role = "assistant"; content = $prefill }
        )
    } else {
        $messages = @(
            @{ role = "system"; content = $systemPrompt },
            @{ role = "user";   content = $userContent }
        )
    }

} else {
    $model = $textModel

    if ($prefill -ne "") {
        $messages = @(
            @{ role = "system";    content = $systemPrompt },
            @{ role = "user";      content = $text },
            @{ role = "assistant"; content = $prefill }
        )
    } else {
        $messages = @(
            @{ role = "system"; content = $systemPrompt },
            @{ role = "user";   content = $text }
        )
    }
}

if (-not $hasImage -and ($Mode -eq "single" -or $Mode -eq "multi" -or $Mode -eq "code")) {
    $max_tokens = 1024
}

# -- Request body -------------------------------------------------------------
$body = @{
    model            = $model
    messages         = $messages
    temperature      = $temperature
    max_completion_tokens = $max_tokens + 1024
    reasoning_effort = $reasoningEffort
}
# Qwen otherwise includes <think> text in content, which breaks letter modes.
# GPT-OSS uses include_reasoning instead of reasoning_format.
if ($hasImage) {
    $body.reasoning_format = "hidden"
} else {
    $body.include_reasoning = $false
}
$body = $body | ConvertTo-Json -Depth 10

# -- API call -----------------------------------------------------------------
try {
    $httpResponse = Invoke-WebRequest -UseBasicParsing `
        -Method POST `
        -Uri "https://api.groq.com/openai/v1/chat/completions" `
        -Headers @{
            "Authorization" = "Bearer $apiKey"
            "Content-Type"  = "application/json; charset=utf-8"
        } `
        -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) `
        -ErrorAction Stop

    # Windows PowerShell 5.1 can misdecode JSON when no response charset is set.
    # Decode the original bytes as UTF-8 before parsing the JSON.
    $httpResponse.RawContentStream.Position = 0
    $responseReader = [System.IO.StreamReader]::new($httpResponse.RawContentStream, [System.Text.Encoding]::UTF8)
    try {
        $response = $responseReader.ReadToEnd() | ConvertFrom-Json
    } finally {
        $responseReader.Dispose()
    }

    if (-not $response.choices -or $response.choices.Count -eq 0) {
        FinishError "API returned no choices. Mode=$Mode Model=$model Raw: $($response | ConvertTo-Json -Depth 5)"
    }

    $raw = $response.choices[0].message.content
} catch {
    $detail = "Mode=$Mode Model=$model | $($_.Exception.Message)"
    if ($_.Exception.Response) {
        try {
            $stream = $_.Exception.Response.GetResponseStream()
            if ($stream.CanSeek) { $stream.Position = 0 }
            $reader = [System.IO.StreamReader]::new($stream)
            $detail += " | HTTP body: " + $reader.ReadToEnd()
            $reader.Dispose()
        } catch {}
    }
    FinishError $detail
}

Finish-Answer $raw $model
