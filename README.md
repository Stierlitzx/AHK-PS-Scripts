# General Assistant

A general-purpose AI assistant hotkey utility for Windows, usable across subjects and everyday tasks without a fixed course context. Captures clipboard text and/or screenshot, sends it to the Groq API, and returns the answer instantly via tooltip and clipboard.

## Files

```
src/
  assistant.ahk           -- Hotkey definitions and IPC orchestration (AHK v2)
  auto_sender.ahk         -- Auxiliary automation script
  gemini.ps1              -- Groq API backend (PowerShell)
  groq_api_key.local.txt  -- Your personal API key (git-ignored)
  groq_api_key.txt        -- Placeholder template (committed, not used if placeholder)
```

## Hotkeys

| Hotkey | Mode | Input | Output |
|---|---|---|---|
| `Ctrl+2` | Casual | clipboard text and/or image | 3-5 sentence natural answer (clipboard only, no tooltip) |
| `Ctrl+3` | Single-choice | clipboard text and/or image | One letter: `B` (clipboard + tooltip) |
| `Ctrl+4` | Multiple-choice | clipboard text and/or image | Letter list: `A, C` (clipboard + tooltip) |
| `Ctrl+5` | Wiki | clipboard text and/or image | Full encyclopedia answer (clipboard only, no tooltip) |
| `Ctrl+7` | Dropdown blanks | question copied from a web page (text + HTML) | One option per blank: `1: PCIe bus` (clipboard + tooltip) |
| `Ctrl+8` | Typed blanks | question copied from a web page (text + HTML) | Exact, case-sensitive value per field: `1: 6` (one field: just the value) (clipboard + tooltip) |
| `Ctrl+9` | Re-read | -- | Shows + copies last saved answer, no API call (clipboard + tooltip) |

All modes copy the result to the clipboard. Modes 3, 4, 7, 8, and 9 also display it as a tooltip for 5 seconds.

`Ctrl+7` is for "select the missing words" questions where each blank is a dropdown. Plain clipboard text does not contain the dropdown options, so the script reads the HTML copy the browser puts in the clipboard alongside it: each `<select>` becomes a numbered blank with its options. Select the whole question in the browser, press `Ctrl+C`, then `Ctrl+7`. If no options are found (copied from a non-browser app), the model just names the phrase that fits each blank.

`Ctrl+8` is for questions with text fields to type into (numbers, terms). Each text field in the HTML copy becomes a numbered blank; without HTML the model numbers the fields in order of appearance. Answers are case-sensitive and exact: only the value, no units or trailing period. With a single field the clipboard holds just the value, ready to paste.

## Setup

### 1. Install AutoHotkey v2

Download from https://www.autohotkey.com — install the v2 branch.

### 2. Add your Groq API key

Create `src/groq_api_key.local.txt` and paste your key (no quotes, no spaces):

```
gsk_yourkeyhere
```

Get a free key at https://console.groq.com

### 3. Fix encoding on non-English Windows (required for Russian/Kazakh locale) (optional if you use English locale)

PowerShell defaults to the regional code page (e.g. Windows-1251) when reading
.ps1 files without a BOM. Run this once after placing gemini.ps1 in the src folder:

```powershell
$p = "C:\path\to\src\gemini.ps1"
[IO.File]::WriteAllText($p, (Get-Content $p -Raw), [Text.UTF8Encoding]::new($true))
```

### 4. Run

Double-click `src/assistant.ahk`. The AHK tray icon confirms it is active.

## How it works

```
Ctrl+Number   ->  AHK reads existing clipboard text  ->  %TEMP%\gemini_input.txt
              ->  AHK captures clipboard image (RunWait, synchronous)
                       ->  %TEMP%\gemini_image.jpg
              ->  AHK launches gemini.ps1 (RunWait, blocks until exit)
                       ->  PS writes gemini.lock   (acquired)
                       ->  PS calls Groq API
                       ->  PS writes gemini_output.txt
                       ->  PS deletes gemini.lock  (released)
              ->  AHK reads output
              ->  result copied to clipboard + shown in tooltip for 5 s
```

The lock file is a write-complete sentinel. AHK reads the output only after
`RunWait` returns, by which point all PS file handles are closed. No sleep-based
polling anywhere in the flow.

## Models

| Input | Model | Notes |
|---|---|---|
| Text only | `openai/gpt-oss-120b` | Production text/reasoning model; available on the Free Plan |
| Image (with or without text) | `qwen/qwen3.8-27b` | Preview vision/reasoning model; available on the Free Plan |

Verified on **2026-10-08** against Groq's [supported models](https://console.groq.com/docs/models), [vision documentation](https://console.groq.com/docs/vision), and [Free Plan limits](https://console.groq.com/docs/rate-limits). Both models currently list 30 requests/minute, 1,000 requests/day, 8,000 tokens/minute, and 200,000 tokens/day; account-specific limits may differ. Qwen is a preview model and may change or be discontinued.

All modes use medium reasoning effort for both text-only and image requests, with 1,024 extra completion tokens reserved for reasoning. Only the final answer is returned: `include_reasoning=false` for GPT-OSS and `reasoning_format=hidden` for Qwen, following Groq's [reasoning documentation](https://console.groq.com/docs/reasoning).

### Offline validation

Run `powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\reasoning_effort.ps1` from the project folder. This checks PowerShell syntax and request construction for every supported mode with text-only, image-only, and combined inputs, without reading API keys or making API calls.

## API key lookup order

1. `GROQ_API_KEY` environment variable
2. `src/groq_api_key.local.txt` (recommended, git-ignored)
3. `src/groq_api_key.txt` (skipped if it still contains the placeholder text)
