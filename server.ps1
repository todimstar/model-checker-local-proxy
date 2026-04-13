param(
    [int[]]$Ports = @(9527, 19527, 29527),
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Add-Type -AssemblyName System.Net.Http

try {
    $protocols = [System.Net.SecurityProtocolType]::Tls12
    if ([Enum]::GetNames([System.Net.SecurityProtocolType]) -contains 'Tls13') {
        $protocols = $protocols -bor [System.Net.SecurityProtocolType]::Tls13
    }
    [System.Net.ServicePointManager]::SecurityProtocol = $protocols
} catch {}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$IndexPath = Join-Path $ScriptDir 'index.html'

if (-not (Test-Path $IndexPath)) {
    throw 'index.html not found.'
}

function Get-StatusText {
    param([int]$StatusCode)

    switch ($StatusCode) {
        200 { return 'OK' }
        204 { return 'No Content' }
        400 { return 'Bad Request' }
        404 { return 'Not Found' }
        405 { return 'Method Not Allowed' }
        500 { return 'Internal Server Error' }
        502 { return 'Bad Gateway' }
        default { return 'OK' }
    }
}

function Get-ByteSlice {
    param(
        [byte[]]$Source,
        [int]$Offset,
        [int]$Length
    )

    if ($Length -le 0) {
        return [byte[]]::new(0)
    }

    $buffer = [byte[]]::new($Length)
    [Array]::Copy($Source, $Offset, $buffer, 0, $Length)
    return $buffer
}

function Find-HeaderEnd {
    param([byte[]]$Bytes)

    for ($i = 0; $i -le $Bytes.Length - 4; $i++) {
        if (
            $Bytes[$i] -eq 13 -and
            $Bytes[$i + 1] -eq 10 -and
            $Bytes[$i + 2] -eq 13 -and
            $Bytes[$i + 3] -eq 10
        ) {
            return ($i + 4)
        }
    }

    return -1
}

function Read-HttpRequest {
    param([Parameter(Mandatory = $true)] $Stream)

    $buffer = [byte[]]::new(4096)
    $bytes = New-Object 'System.Collections.Generic.List[byte]'
    $headerEnd = -1

    while ($headerEnd -lt 0) {
        $read = $Stream.Read($buffer, 0, $buffer.Length)
        if ($read -le 0) {
            throw 'Client disconnected before sending a valid request.'
        }

        for ($i = 0; $i -lt $read; $i++) {
            $bytes.Add($buffer[$i])
        }

        $current = $bytes.ToArray()
        $headerEnd = Find-HeaderEnd -Bytes $current
    }

    $allBytes = $bytes.ToArray()
    $headerBytes = Get-ByteSlice -Source $allBytes -Offset 0 -Length $headerEnd
    $headerText = [System.Text.Encoding]::ASCII.GetString($headerBytes)
    $headerLines = $headerText -split "`r`n"
    $requestLine = $headerLines[0].Split(' ')

    if ($requestLine.Length -lt 2) {
        throw 'Invalid HTTP request line.'
    }

    $headers = @{}
    for ($lineIndex = 1; $lineIndex -lt $headerLines.Length; $lineIndex++) {
        $line = $headerLines[$lineIndex]
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }

        $parts = $line -split ':', 2
        if ($parts.Length -eq 2) {
            $headers[$parts[0].Trim().ToLowerInvariant()] = $parts[1].Trim()
        }
    }

    $contentLength = 0
    if ($headers.ContainsKey('content-length')) {
        [void][int]::TryParse($headers['content-length'], [ref]$contentLength)
    }

    $bodyBytes = if ($allBytes.Length -gt $headerEnd) {
        Get-ByteSlice -Source $allBytes -Offset $headerEnd -Length ($allBytes.Length - $headerEnd)
    } else {
        [byte[]]::new(0)
    }

    while ($bodyBytes.Length -lt $contentLength) {
        $remaining = $contentLength - $bodyBytes.Length
        $read = $Stream.Read($buffer, 0, [Math]::Min($buffer.Length, $remaining))
        if ($read -le 0) {
            break
        }

        $merged = [byte[]]::new($bodyBytes.Length + $read)
        [Array]::Copy($bodyBytes, 0, $merged, 0, $bodyBytes.Length)
        [Array]::Copy($buffer, 0, $merged, $bodyBytes.Length, $read)
        $bodyBytes = $merged
    }

    if ($contentLength -gt 0 -and $bodyBytes.Length -gt $contentLength) {
        $bodyBytes = Get-ByteSlice -Source $bodyBytes -Offset 0 -Length $contentLength
    }

    $bodyText = if ($bodyBytes.Length -gt 0) {
        [System.Text.Encoding]::UTF8.GetString($bodyBytes)
    } else {
        ''
    }

    return [pscustomobject]@{
        Method = $requestLine[0].ToUpperInvariant()
        RawTarget = $requestLine[1]
        Path = ($requestLine[1] -split '\?', 2)[0]
        Headers = $headers
        Body = $bodyText
    }
}

function Write-HttpResponse {
    param(
        [Parameter(Mandatory = $true)] $Stream,
        [Parameter(Mandatory = $true)] [int]$StatusCode,
        [Parameter(Mandatory = $true)] [string]$Body,
        [string]$ContentType = 'application/json; charset=utf-8'
    )

    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $statusText = Get-StatusText -StatusCode $StatusCode
    $headers = @(
        "HTTP/1.1 $StatusCode $statusText",
        "Content-Type: $ContentType",
        "Content-Length: $($bodyBytes.Length)",
        'Connection: close',
        'Cache-Control: no-store',
        'Access-Control-Allow-Origin: *',
        'Access-Control-Allow-Headers: Content-Type, Authorization',
        'Access-Control-Allow-Methods: GET, POST, OPTIONS',
        '',
        ''
    ) -join "`r`n"

    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($headers)
    $Stream.Write($headerBytes, 0, $headerBytes.Length)
    if ($bodyBytes.Length -gt 0) {
        $Stream.Write($bodyBytes, 0, $bodyBytes.Length)
    }
}

function ConvertTo-JsonText {
    param($Payload)
    return ($Payload | ConvertTo-Json -Depth 12)
}

function Normalize-BaseUrl {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return ''
    }

    $trimmed = $Value.Trim()
    $trimmed = $trimmed -replace '/+$', ''
    $trimmed = $trimmed -replace '/models$', ''
    return $trimmed
}

function Invoke-RemoteModelsRequest {
    param(
        [Parameter(Mandatory = $true)] [string]$Base,
        [string]$Key,
        [int]$Timeout = 20
    )

    $normalizedBase = Normalize-BaseUrl $Base
    if ([string]::IsNullOrWhiteSpace($normalizedBase)) {
        throw 'Base URL is required.'
    }

    $targetUrl = "$normalizedBase/models"
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds($Timeout)

    try {
        $request = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $targetUrl)
        $request.Headers.Accept.ParseAdd('application/json')
        if (-not [string]::IsNullOrWhiteSpace($Key)) {
            $request.Headers.Authorization = New-Object System.Net.Http.Headers.AuthenticationHeaderValue('Bearer', $Key.Trim())
        }

        $response = $client.SendAsync($request).GetAwaiter().GetResult()
        try {
            $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            return [pscustomobject]@{
                StatusCode = [int]$response.StatusCode
                StatusDescription = [string]$response.ReasonPhrase
                Body = $body
                TargetUrl = $targetUrl
            }
        } finally {
            $response.Dispose()
            $request.Dispose()
        }
    } finally {
        $client.Dispose()
        $handler.Dispose()
    }
}

$Listener = $null
$Port = $null

foreach ($Candidate in $Ports) {
    try {
        $CandidateListener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Candidate)
        $CandidateListener.Start()
        $Listener = $CandidateListener
        $Port = $Candidate
        break
    } catch {
        if ($CandidateListener) {
            try { $CandidateListener.Stop() } catch {}
        }
    }
}

if ($null -eq $Listener) {
    throw 'Failed to start local listener on 9527/19527/29527.'
}

$EntryUrl = "http://127.0.0.1:$Port/"
Write-Host "Local proxy started: $EntryUrl" -ForegroundColor Green
Write-Host 'Close this window to stop the server.' -ForegroundColor Yellow

if (-not $NoBrowser) {
    Start-Process $EntryUrl | Out-Null
}

try {
    while ($true) {
        $Client = $Listener.AcceptTcpClient()
        try {
            $Client.ReceiveTimeout = 10000
            $Client.SendTimeout = 10000
            $Stream = $Client.GetStream()

            try {
                $Request = Read-HttpRequest -Stream $Stream

                if ($Request.Method -eq 'OPTIONS') {
                    Write-HttpResponse -Stream $Stream -StatusCode 204 -Body '' -ContentType 'text/plain; charset=utf-8'
                }
                elseif ($Request.Path -eq '/') {
                    $html = Get-Content -Path $IndexPath -Encoding UTF8 -Raw
                    Write-HttpResponse -Stream $Stream -StatusCode 200 -Body $html -ContentType 'text/html; charset=utf-8'
                }
                elseif ($Request.Path -eq '/health') {
                    $payload = @{
                        ok = $true
                        port = $Port
                        now = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                    }
                    Write-HttpResponse -Stream $Stream -StatusCode 200 -Body (ConvertTo-JsonText -Payload $payload)
                }
                elseif ($Request.Path -eq '/api/models') {
                    if ($Request.Method -ne 'POST') {
                        Write-HttpResponse -Stream $Stream -StatusCode 405 -Body (ConvertTo-JsonText -Payload @{
                            error = 'Method Not Allowed'
                            message = 'Use POST for /api/models.'
                        })
                    }
                    elseif ([string]::IsNullOrWhiteSpace($Request.Body)) {
                        Write-HttpResponse -Stream $Stream -StatusCode 400 -Body (ConvertTo-JsonText -Payload @{
                            error = 'Bad Request'
                            message = 'Request body is empty.'
                        })
                    }
                    else {
                        try {
                            $payload = $Request.Body | ConvertFrom-Json
                        } catch {
                            $payload = $null
                        }

                        if ($null -eq $payload) {
                            Write-HttpResponse -Stream $Stream -StatusCode 400 -Body (ConvertTo-JsonText -Payload @{
                                error = 'Bad Request'
                                message = 'Request body is not valid JSON.'
                            })
                        }
                        else {
                            try {
                                $timeout = 20
                                if ($payload.timeout) {
                                    $timeout = [Math]::Max(3, [Math]::Min(120, [int]$payload.timeout))
                                }

                                $remote = Invoke-RemoteModelsRequest -Base ([string]$payload.base) -Key ([string]$payload.key) -Timeout $timeout
                                $parsed = $null
                                if (-not [string]::IsNullOrWhiteSpace($remote.Body)) {
                                    try {
                                        $parsed = $remote.Body | ConvertFrom-Json
                                    } catch {
                                        $parsed = $null
                                    }
                                }

                                Write-HttpResponse -Stream $Stream -StatusCode $remote.StatusCode -Body (ConvertTo-JsonText -Payload @{
                                    ok = ($remote.StatusCode -ge 200 -and $remote.StatusCode -lt 300)
                                    targetUrl = $remote.TargetUrl
                                    statusCode = $remote.StatusCode
                                    statusText = $remote.StatusDescription
                                    data = $parsed
                                    raw = $remote.Body
                                })
                            } catch {
                                Write-HttpResponse -Stream $Stream -StatusCode 502 -Body (ConvertTo-JsonText -Payload @{
                                    error = 'Proxy Error'
                                    message = $_.Exception.Message
                                })
                            }
                        }
                    }
                }
                else {
                    Write-HttpResponse -Stream $Stream -StatusCode 404 -Body (ConvertTo-JsonText -Payload @{
                        error = 'Not Found'
                        path = $Request.Path
                    })
                }
            } catch {
                Write-HttpResponse -Stream $Stream -StatusCode 500 -Body (ConvertTo-JsonText -Payload @{
                    error = 'Internal Server Error'
                    message = $_.Exception.Message
                })
            } finally {
                $Stream.Dispose()
            }
        } finally {
            $Client.Close()
        }
    }
} finally {
    if ($Listener) {
        $Listener.Stop()
    }
}
