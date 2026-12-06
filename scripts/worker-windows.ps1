[CmdletBinding()]
param(
    [ValidateSet("Configure", "ConfigureSearch", "ConfigureLiterature", "Doctor", "Once", "Run")]
    [string]$Action = "Run",
    [uri]$ControlUrl,
    [ValidatePattern('^gemini-[a-z0-9.-]+$')]
    [string]$GeminiModel = "gemini-3.8-flash"
)
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$private = Join-Path $env:LOCALAPPDATA "Scout"
$credentialFile = Join-Path $private "worker.xml"
$searchCredentialFile = Join-Path $private "tavily.xml"
$literatureCredentialFile = Join-Path $private "paperqa.xml"
if ($Action -eq "ConfigureLiterature") {
    $paperPython = Join-Path $root 'worker\.venv\Scripts\python.exe'
    if (-not (Test-Path -LiteralPath $paperPython)) { throw 'Install the Scout worker environment first.' }
    & $paperPython -c "import importlib.util,sys; sys.exit(0 if importlib.util.find_spec('paperqa') else 1)"
    if ($LASTEXITCODE -ne 0) { throw 'Install PaperQA first: in worker, run uv sync --locked --extra literature.' }
    Write-Output "PaperQA will use $GeminiModel and this Gemini project's quota/billing."
    Write-Output 'Scout allows up to 10 literature reviews per day, six sources and five evidence passages per review.'
    $modelSecret = Read-Host "Gemini API key (masked; stays on this computer)" -AsSecureString
    if ($modelSecret.Length -lt 20) { throw 'Enter the full Gemini API key.' }
    $modelCredential = [pscredential]::new("gemini/$GeminiModel", $modelSecret)
    $metadata = Invoke-RestMethod -Uri "https://generativelanguage.googleapis.com/v1beta/models/$GeminiModel" -Headers @{
        'x-goog-api-key' = $modelCredential.GetNetworkCredential().Password
    } -TimeoutSec 20
    if ('generateContent' -notin $metadata.supportedGenerationMethods) { throw 'This model does not support text generation.' }
    New-Item -ItemType Directory -Force $private | Out-Null
    $modelCredential | Export-Clixml -LiteralPath $literatureCredentialFile
    Write-Output 'Gemini model metadata access verified; key encrypted for this Windows account. Restarting the Scout worker.'
    & (Join-Path $PSScriptRoot 'start-windows.ps1') -NoBrowser -RestartWorker
    exit 0
}
if ($Action -eq "ConfigureSearch") {
    $searchSecret = Read-Host "Tavily API key" -AsSecureString
    $searchCredential = [pscredential]::new('tavily-free-verified', $searchSecret)
    $usage = Invoke-RestMethod -Uri 'https://api.tavily.com/usage' -Headers @{
        Authorization = 'Bearer ' + $searchCredential.GetNetworkCredential().Password
    } -TimeoutSec 20
    if ($usage.account.current_plan -ne 'Researcher' -or $usage.account.plan_limit -ne 1000 -or
        $usage.account.paygo_usage -gt 0 -or $usage.account.plan_usage -ge $usage.account.plan_limit) {
        throw 'Scout requires an available free Researcher allowance before enabling web search.'
    }
    New-Item -ItemType Directory -Force $private | Out-Null
    $searchCredential | Export-Clixml -LiteralPath $searchCredentialFile
    Write-Output 'Tavily key verified and encrypted for this Windows account. Restart the worker to use it.'
    exit 0
}
if ($Action -eq "Configure") {
    if ($null -eq $ControlUrl -or $ControlUrl.Scheme -ne "https" -or
        $ControlUrl.AbsolutePath -ne "/functions/v1/worker-control" -or
        $ControlUrl.UserInfo -or $ControlUrl.Query -or $ControlUrl.Fragment) {
        throw "Use the registered project's HTTPS /functions/v1/worker-control URL."
    }
    New-Item -ItemType Directory -Force $private | Out-Null
    $token = Read-Host "Scoped worker token" -AsSecureString
    if ($token.Length -lt 32) { throw "Enter the full worker credential." }
    # Windows DPAPI binds this credential to this account on this machine.
    $credential = New-Object System.Management.Automation.PSCredential ($ControlUrl.AbsoluteUri, $token)
    $credential | Export-Clixml -LiteralPath $credentialFile
    Write-Output "Worker configuration saved for this Windows account."
    exit 0
}
$python = Join-Path $root "worker\.venv\Scripts\python.exe"
if (-not (Test-Path -LiteralPath $python)) { throw "Install the locked worker environment first." }
$credential = Import-Clixml -LiteralPath $credentialFile
$env:SCOUT_CONTROL_URL = $credential.UserName
$env:SCOUT_WORKER_TOKEN = $credential.GetNetworkCredential().Password
try {
    $env:SCOUT_LITERATURE_ENABLED = '1'
    $env:SCOUT_PERSONAL_KEYS_ENABLED = '1'
    $env:TIKTOKEN_CACHE_DIR = Join-Path $root '.scout-local\tiktoken'
    if (Test-Path -LiteralPath $literatureCredentialFile) {
        $literatureCredential = Import-Clixml -LiteralPath $literatureCredentialFile
        $env:GEMINI_API_KEY = $literatureCredential.GetNetworkCredential().Password
        $env:SCOUT_PAPERQA_MODEL = $literatureCredential.UserName
        Remove-Variable literatureCredential
    }
    if (Test-Path -LiteralPath $searchCredentialFile) {
        Remove-Item Env:TAVILY_API_KEY -ErrorAction SilentlyContinue
        Remove-Item Env:SCOUT_TAVILY_FREE_ACCOUNT_VERIFIED -ErrorAction SilentlyContinue
        $searchCredential = Import-Clixml -LiteralPath $searchCredentialFile
        $searchKey = $searchCredential.GetNetworkCredential().Password
        try {
            $usage = Invoke-RestMethod -Uri 'https://api.tavily.com/usage' -Headers @{
                Authorization = 'Bearer ' + $searchKey
            } -TimeoutSec 20
            if ($usage.account.current_plan -eq 'Researcher' -and $usage.account.plan_limit -eq 1000 -and
                $usage.account.paygo_usage -eq 0 -and $usage.account.plan_usage -lt $usage.account.plan_limit) {
                $env:TAVILY_API_KEY = $searchKey
                $env:SCOUT_TAVILY_FREE_ACCOUNT_VERIFIED = '1'
            } else {
                Write-Warning 'Web search is unavailable: the free account allowance needs review.'
            }
        } catch {
            Write-Warning 'Web search is unavailable: the account allowance could not be verified.'
        }
        Remove-Variable searchKey,searchCredential -ErrorAction SilentlyContinue
    }
    $arguments = @("-m", "scout_worker")
    if ($Action -eq "Doctor") { $arguments += "doctor" } else { $arguments += "run" }
    if ($Action -eq "Once") { $arguments += "--once" }
    $arguments += @("--sources", (Join-Path $root "config\sources"),
                    "--cache", (Join-Path $private "observations.sqlite3"))
    & $python @arguments
    $result = $LASTEXITCODE
} finally {
    Remove-Item Env:SCOUT_WORKER_TOKEN -ErrorAction SilentlyContinue
    Remove-Item Env:SCOUT_CONTROL_URL -ErrorAction SilentlyContinue
    Remove-Item Env:TAVILY_API_KEY -ErrorAction SilentlyContinue
    Remove-Item Env:SCOUT_TAVILY_FREE_ACCOUNT_VERIFIED -ErrorAction SilentlyContinue
    Remove-Item Env:GEMINI_API_KEY -ErrorAction SilentlyContinue
    Remove-Item Env:SCOUT_PAPERQA_MODEL -ErrorAction SilentlyContinue
    Remove-Item Env:SCOUT_LITERATURE_ENABLED -ErrorAction SilentlyContinue
    Remove-Item Env:TIKTOKEN_CACHE_DIR -ErrorAction SilentlyContinue
}
exit $result
