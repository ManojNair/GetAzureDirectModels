<#
.SYNOPSIS
    Retrieves the list of Foundry Models "sold directly by Azure" from the
    Microsoft Learn MCP server.

.DESCRIPTION
    Speaks JSON-RPC 2.0 over the MCP Streamable HTTP transport to
    https://learn.microsoft.com/api/mcp (public, no auth), calls
    microsoft_docs_search + microsoft_docs_fetch, and returns the result
    as JSON (or a PowerShell object with -AsObject).

.EXAMPLE
    Import-Module ./AzureDirectModels.psm1
    Get-AzureDirectModel | Out-File models.json

.EXAMPLE
    Get-AzureDirectModel -OutFile models.json

.EXAMPLE
    $models = Get-AzureDirectModel -AsObject
    $models.pages[0].model_ids

.NOTES
    Requires PowerShell 7+ (uses -SkipHttpErrorCheck).
#>

#Requires -Version 7.0

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:McpUrl  = 'https://learn.microsoft.com/api/mcp'

$script:DocUrls = @(
    'https://learn.microsoft.com/en-us/azure/ai-foundry/foundry-models/concepts/models-sold-directly-by-azure?pivots=azure-openai',
    'https://learn.microsoft.com/en-us/azure/ai-foundry/foundry-models/concepts/models-sold-directly-by-azure?pivots=azure-direct-others'
)

# Regex alternatives for likely model IDs across providers.
$script:ModelIdAlternatives = @(
    'gpt[-\w.]+',
    'o\d[-\w]*',
    'codex[-\w]*',
    'sora[-\w]*',
    'text-embedding[-\w]+',
    'computer-use[-\w]*',
    'whisper',
    'tts(?:-hd)?',
    'FLUX[\w.\-\[\] ]+',
    'Cohere[-\w.]+',
    'embed-v[-\w.]+',
    'DeepSeek[-\w.]+',
    'Llama[-\w.\-]+',
    'MAI-[\w.\-]+',
    'model-router',
    '[Mm]istral[-\w.]+',
    'Kimi[-\w.\-]+',
    'grok[-\w.\-]+'
) -join '|'

function ConvertFrom-McpSseBody {
    [CmdletBinding()]
    param([string]$Body)

    $messages = [System.Collections.Generic.List[object]]::new()
    foreach ($frame in ($Body -split '(?:\r?\n){2,}')) {
        $dataLines = [System.Collections.Generic.List[string]]::new()
        foreach ($line in ($frame -split '\r?\n')) {
            if ($line -match '^data:\s?(.*)$') {
                $dataLines.Add($Matches[1])
            }
        }
        if ($dataLines.Count -gt 0) {
            $joined = $dataLines -join "`n"
            try {
                $messages.Add(($joined | ConvertFrom-Json -Depth 64))
            } catch {
                # Ignore non-JSON SSE comments / keep-alives.
            }
        }
    }
    return , $messages
}

function Invoke-LearnMcp {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Payload,

        [string]$SessionId
    )

    $headers = @{
        'Accept' = 'application/json, text/event-stream'
    }
    if ($SessionId) { $headers['Mcp-Session-Id'] = $SessionId }

    $body = $Payload | ConvertTo-Json -Depth 32 -Compress

    $response = Invoke-WebRequest -Uri $script:McpUrl `
        -Method Post `
        -Headers $headers `
        -ContentType 'application/json' `
        -Body $body `
        -SkipHttpErrorCheck

    if ($response.StatusCode -ge 400) {
        throw "MCP request failed ($($response.StatusCode)): $($response.Content)"
    }

    $contentType = $response.Headers['Content-Type']
    if ($contentType -is [System.Array]) { $contentType = $contentType[0] }

    $newSessionId = $null
    if ($response.Headers.ContainsKey('Mcp-Session-Id')) {
        $newSessionId = $response.Headers['Mcp-Session-Id']
        if ($newSessionId -is [System.Array]) { $newSessionId = $newSessionId[0] }
    }

    $result = $null
    if ($response.Content) {
        if ($contentType -match 'text/event-stream') {
            $messages = ConvertFrom-McpSseBody -Body $response.Content
            # Return the last message that carries a JSON-RPC result/error.
            $result = $messages | Where-Object {
                $_.PSObject.Properties.Name -contains 'result' -or
                $_.PSObject.Properties.Name -contains 'error'
            } | Select-Object -Last 1
            if (-not $result) { $result = $messages | Select-Object -Last 1 }
        } else {
            $result = $response.Content | ConvertFrom-Json -Depth 64
        }
    }

    return [pscustomobject]@{
        Result    = $result
        SessionId = $newSessionId
    }
}

function Get-McpToolText {
    [CmdletBinding()]
    param($CallResult)

    if (-not $CallResult) { return '' }
    if (-not $CallResult.PSObject.Properties.Name -contains 'result') { return '' }
    $content = $CallResult.result.content
    if (-not $content) { return '' }

    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $content) {
        if ($item.type -eq 'text' -and $item.text) {
            $parts.Add($item.text)
        }
    }
    return ($parts -join "`n")
}

function Get-ModelIdFromMarkdown {
    [CmdletBinding()]
    param([string]$Markdown)

    if (-not $Markdown) { return @() }

    $pattern = '`(' + $script:ModelIdAlternatives + ')`'
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $ids  = [System.Collections.Generic.List[string]]::new()
    foreach ($m in [regex]::Matches($Markdown, $pattern)) {
        $id = $m.Groups[1].Value
        if ($seen.Add($id)) { $ids.Add($id) }
    }
    return , $ids.ToArray()
}

function Get-AzureDirectModel {
    <#
    .SYNOPSIS
        Returns the catalogue of Foundry Models sold directly by Azure.

    .PARAMETER OutFile
        Optional path to write the JSON result to.

    .PARAMETER AsObject
        Return a PowerShell object instead of a JSON string.

    .PARAMETER IncludeMarkdown
        Include the full markdown of each Learn page in the output
        (off by default to keep the JSON small).
    #>
    [CmdletBinding()]
    [OutputType([string], [pscustomobject])]
    param(
        [string]$OutFile,
        [switch]$AsObject,
        [switch]$IncludeMarkdown
    )

    # 1. initialize
    Write-Verbose "Initializing MCP session at $script:McpUrl"
    $init = Invoke-LearnMcp -Payload @{
        jsonrpc = '2.0'
        id      = 1
        method  = 'initialize'
        params  = @{
            protocolVersion = '2025-06-18'
            capabilities    = @{}
            clientInfo      = @{
                name    = 'AzureDirectModels.psm1'
                version = '1.0.0'
            }
        }
    }
    $sessionId = $init.SessionId

    # 2. initialized notification (no response body expected)
    $null = Invoke-LearnMcp -SessionId $sessionId -Payload @{
        jsonrpc = '2.0'
        method  = 'notifications/initialized'
        params  = @{}
    }

    $reqId = 2

    # 3. broad search for context
    Write-Verbose 'Calling microsoft_docs_search'
    $search = Invoke-LearnMcp -SessionId $sessionId -Payload @{
        jsonrpc = '2.0'
        id      = ($reqId++)
        method  = 'tools/call'
        params  = @{
            name      = 'microsoft_docs_search'
            arguments = @{ question = 'Foundry Models sold directly by Azure list' }
        }
    }
    $searchText = Get-McpToolText -CallResult $search.Result

    # 4. fetch both pivot pages for the authoritative tables
    $pages = [System.Collections.Generic.List[object]]::new()
    foreach ($url in $script:DocUrls) {
        Write-Verbose "Calling microsoft_docs_fetch on $url"
        $fetched = Invoke-LearnMcp -SessionId $sessionId -Payload @{
            jsonrpc = '2.0'
            id      = ($reqId++)
            method  = 'tools/call'
            params  = @{
                name      = 'microsoft_docs_fetch'
                arguments = @{ url = $url }
            }
        }
        $markdown = Get-McpToolText -CallResult $fetched.Result
        $page = [ordered]@{
            url       = $url
            model_ids = Get-ModelIdFromMarkdown -Markdown $markdown
        }
        if ($IncludeMarkdown) { $page.markdown = $markdown }
        $pages.Add([pscustomobject]$page)
    }

    $output = [pscustomobject][ordered]@{
        source         = 'Microsoft Learn MCP Server (microsoft_docs_*)'
        mcp_endpoint   = $script:McpUrl
        retrieved_at   = (Get-Date).ToUniversalTime().ToString('o')
        search_excerpt = $searchText
        pages          = $pages
    }

    $json = $output | ConvertTo-Json -Depth 64

    if ($OutFile) {
        Set-Content -Path $OutFile -Value $json -Encoding utf8
        Write-Verbose "Wrote $OutFile"
    }

    if ($AsObject) { return $output }
    return $json
}

Export-ModuleMember -Function Get-AzureDirectModel
