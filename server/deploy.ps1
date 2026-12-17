<#
.SYNOPSIS
    Deploy the duet-bridge FastMCP server to Cloud Run in australia-southeast1.

.DESCRIPTION
    Prerequisites the user must have completed:
      1. `gcloud auth login` already done.
      2. A GCP project with billing enabled. (Script will prompt if `gcloud
         config get project` is unset.)
      3. OPENAI_API_KEY stored in Secret Manager as `duet-openai-key`. The
         script will create the secret from a prompt if it is absent.

    The script enables required APIs (run.googleapis.com,
    secretmanager.googleapis.com, cloudbuild.googleapis.com) before deploy.

.PARAMETER Project
    GCP project id. Defaults to asc-router — where the live duet-bridge
    service runs. This is NOT the ambient `gcloud config` project on this
    machine; deploying to the config default would create a second service
    with a different URL while the claude.ai connector kept using the old one.

.PARAMETER Region
    Defaults to australia-southeast1.

.PARAMETER ServiceName
    Defaults to duet-bridge.

.PARAMETER PartnerModel
    Defaults to gpt-6.3-astra.
#>
[CmdletBinding()]
param(
    [string]$Project      = 'asc-router',
    [string]$Region       = 'australia-southeast1',
    [string]$ServiceName  = 'duet-bridge',
    [string]$PartnerModel = 'gpt-6.3-astra'
)

$ErrorActionPreference = 'Stop'

function Require-Gcloud {
    $g = Get-Command gcloud -ErrorAction SilentlyContinue
    if (-not $g) {
        throw "gcloud CLI not found. Install Google Cloud SDK and run 'gcloud auth login' first."
    }
}

# gcloud writes routine progress to stderr. Under this script's
# $ErrorActionPreference='Stop' (PowerShell 5.1) those writes surface as
# terminating NativeCommandError exceptions and abort an otherwise-successful
# deploy. These helpers merge stderr back into the output stream (so it stays
# visible) and gate on the real success signal -- $LASTEXITCODE -- instead.
function Invoke-Gcloud {
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromRemainingArguments)][string[]]$GcloudArgs)
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 0
    & gcloud @GcloudArgs 2>&1 | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) { [Console]::Error.WriteLine($_.ToString()) }
        else { $_ }
    }
    if ($LASTEXITCODE -ne 0) { throw "gcloud $($GcloudArgs -join ' ') failed with exit $LASTEXITCODE" }
}

function Invoke-GcloudPiped {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$InputText,
        [Parameter(Mandatory, ValueFromRemainingArguments)][string[]]$GcloudArgs
    )
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 0
    $InputText | & gcloud @GcloudArgs 2>&1 | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) { [Console]::Error.WriteLine($_.ToString()) }
        else { $_ }
    }
    if ($LASTEXITCODE -ne 0) { throw "gcloud $($GcloudArgs -join ' ') failed with exit $LASTEXITCODE" }
}

function Test-GcloudResource {
    param([Parameter(Mandatory)][string[]]$GcloudArgs)
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 0
    & gcloud @GcloudArgs 2>&1 | Out-Null
    $ok = ($LASTEXITCODE -eq 0)
    $ErrorActionPreference = 'Stop'
    return $ok
}

Require-Gcloud

if (-not $Project) {
    $Project = (& gcloud config get-value project 2>$null)
    if (-not $Project -or $Project -eq '(unset)') {
        $Project = Read-Host -Prompt 'Enter GCP project id'
    }
}
if (-not $Project) { throw 'No GCP project id provided.' }

Write-Output "project=$Project region=$Region service=$ServiceName partner_model=$PartnerModel"

Write-Output 'Enabling required APIs...'
Invoke-Gcloud services enable run.googleapis.com secretmanager.googleapis.com cloudbuild.googleapis.com --project $Project

# Ensure Secret Manager secret exists.
$secretName = 'duet-openai-key'
$existing = & gcloud secrets describe $secretName --project $Project 2>$null
if ($LASTEXITCODE -ne 0) {
    $apiKey = Read-Host -Prompt 'Enter OPENAI_API_KEY (will be stored in Secret Manager)' -AsSecureString
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($apiKey)
    $apiKeyPlain = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
    [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    Write-Output 'Creating secret duet-openai-key...'
    Invoke-GcloudPiped -InputText $apiKeyPlain secrets create $secretName --data-file=- --replication-policy=automatic --project $Project
} else {
    Write-Output "Secret $secretName already exists; using latest version."
}

# Ensure bearer-token secret exists (gates the public Cloud Run endpoint).
$bearerSecretName = 'duet-mcp-bearer'
$bearerExisting = & gcloud secrets describe $bearerSecretName --project $Project 2>$null
if ($LASTEXITCODE -ne 0) {
    Write-Output "Generating new bearer token and storing in Secret Manager as $bearerSecretName..."
    $bytes = New-Object byte[] 32
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $bearerPlain = [Convert]::ToBase64String($bytes)
    Invoke-GcloudPiped -InputText $bearerPlain secrets create $bearerSecretName --data-file=- --replication-policy=automatic --project $Project
    Write-Output ''
    Write-Output '=== COPY THIS BEARER TOKEN (you will paste it into claude.ai) ==='
    Write-Output $bearerPlain
    Write-Output '================================================================='
    Write-Output ''
} else {
    Write-Output "Secret $bearerSecretName already exists; using latest version. Retrieve with:"
    Write-Output "  gcloud secrets versions access latest --secret=$bearerSecretName --project=$Project"
}

# Anthropic key (Opus role for the server-side duet_run tool). Optional: if the
# secret is absent we deploy without it and duet_run reports itself unavailable
# until the secret is added and the service is redeployed. Create it with:
#   echo -n "<your-anthropic-key>" | gcloud secrets create duet-anthropic-key \
#       --data-file=- --replication-policy=automatic --project=<project>
$anthropicSecretName = 'duet-anthropic-key'
# Probe for the secret without letting gcloud's NOT_FOUND stderr abort the script
# under $ErrorActionPreference='Stop' (PowerShell 5.1 wraps native stderr as a
# terminating NativeCommandError). Continue + swallow, gate on $LASTEXITCODE.
$anthropicExists = $false
try {
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 0
    & gcloud secrets describe $anthropicSecretName --project $Project 2>&1 | Out-Null
    $anthropicExists = ($LASTEXITCODE -eq 0)
} catch {
    $anthropicExists = $false
} finally {
    $ErrorActionPreference = 'Stop'
}
$secretMap = "OPENAI_API_KEY=$($secretName):latest,DUET_MCP_BEARER=$($bearerSecretName):latest"
if ($anthropicExists) {
    Write-Output "Secret $anthropicSecretName found; enabling server-side duet_run (Opus role)."
    $secretMap += ",ANTHROPIC_API_KEY=$($anthropicSecretName):latest"
    # Ensure the Cloud Run runtime service account can read the secret (idempotent).
    $projNum = (& gcloud projects describe $Project --format 'value(projectNumber)' 2>$null)
    if ($projNum) {
        $runtimeSa = "$projNum-compute@developer.gserviceaccount.com"
        Write-Output "Ensuring $runtimeSa can access $anthropicSecretName..."
        Invoke-Gcloud secrets add-iam-policy-binding $anthropicSecretName `
            --member "serviceAccount:$runtimeSa" `
            --role roles/secretmanager.secretAccessor `
            --project $Project | Out-Null
    }
} else {
    Write-Output "Secret $anthropicSecretName NOT found; deploying without it (duet_run will report unavailable)."
    Write-Output "  Add it later, then re-run this script:"
    Write-Output "  echo -n '<key>' | gcloud secrets create $anthropicSecretName --data-file=- --replication-policy=automatic --project=$Project"
}

$srcDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# Durable session state: suspended GPT turns must survive Cloud Run instance
# recycling during long orchestrator-side research pauses (/tmp dies with the
# instance). Bucket is created once; runtime SA gets object access.
$stateBucket = "$Project-duet-state"
if (-not (Test-GcloudResource @('storage', 'buckets', 'describe', "gs://$stateBucket", "--project=$Project"))) {
    Write-Output "Creating state bucket gs://$stateBucket..."
    Invoke-Gcloud storage buckets create "gs://$stateBucket" --location $Region --project $Project --uniform-bucket-level-access
}
$projNumState = (& gcloud projects describe $Project --format 'value(projectNumber)' 2>$null)
if ($projNumState) {
    Invoke-Gcloud storage buckets add-iam-policy-binding "gs://$stateBucket" `
        --member "serviceAccount:$projNumState-compute@developer.gserviceaccount.com" `
        --role roles/storage.objectAdmin --project $Project | Out-Null
}

Write-Output 'Deploying to Cloud Run...'
# Invoke-Gcloud already throws on a non-zero exit, so no separate check is needed.
Invoke-Gcloud run deploy $ServiceName `
    --source $srcDir `
    --region $Region `
    --project $Project `
    --allow-unauthenticated `
    --set-env-vars "OPENAI_PARTNER_MODEL=$PartnerModel,DUET_TRANSPORT=http,DUET_STATE_DIR=/tmp/duet-state,DUET_STATE_GCS_BUCKET=$stateBucket,DUET_ITERATION_CAP=8,DUET_CONFIDENCE_THRESHOLD=95,DUET_OPUS_MODEL=claude-fable-5-2,DUET_OPENAI_TIMEOUT=150,DUET_MAX_OUTPUT_TOKENS=8000,DUET_GPT_REASONING_EFFORT=medium,DUET_MAX_TOTAL_DOC_CHARS=120000,DUET_MAX_TOOL_RESULT_CHARS=60000,DUET_RATE_LIMIT_RETRIES=2,DUET_RATE_LIMIT_BACKOFF=5,DUET_CALL_BUDGET=165" `
    --set-secrets $secretMap `
    --memory 512Mi `
    --cpu 1 `
    --concurrency 4 `
    --max-instances 3 `
    --timeout 3600

Write-Output 'Fetching service URL...'
$url = Invoke-Gcloud run services describe $ServiceName --region $Region --project $Project --format 'value(status.url)'
Write-Output "DUET_BRIDGE_URL=$url"
Write-Output ''
Write-Output 'Done. Set DUET_BRIDGE_URL in your local .env to point Claude Code at this service.'
