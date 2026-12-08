<#
.SYNOPSIS
    Launces web server on this device to remotely run Powershell cmdlets.
.DESCRIPTION
    Using the HTTPListener class, runs a mini web server that allows other devices to remotely run PowerShell
    cmdlets on the host device. This is useful for running cmdlets that are tied to modules you do not want to
    distribute.
.NOTES
    TODO
    [ ] Authentication and ACL
    [ ] Cross-origin protection
    [x] Dispose instances
    [x] Persistent runspace
    [x] Async cmdlet execution
    [x] Cmdlet cancel
    [x] Stream handling
    [x] Cmdlet history
    [ ] Concurrent HTTP request handling
    [x] **Tab completion**
    [-] HTTP routing (WIP)
    [ ] Streaming cmdlet output
    [ ] Script params
    [ ] Interactive host
#>

param(
    # Port to host the web server on. 8080 by default.
    [int[]] $Port = 8080
)

Add-Type -AssemblyName System.Net.HttpListener

$html = Get-Content "$PSScriptRoot/index.html" -ErrorAction Stop

$hostname = [System.Net.Dns]::GetHostName().ToLowerInvariant()
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://localhost:8080/")
$listener.Prefixes.Add("http://${hostname}:8080/")
foreach ($address in ([System.Net.Dns]::GetHostEntry($hostname).AddressList | Where-Object AddressFamily -EQ 'InterNetwork')) {
    $fqdn = [System.Net.Dns]::GetHostEntry($address.IPAddressToString).HostName.ToLowerInvariant()
    $listener.Prefixes.Add("http://${fqdn}:8080/")
}
$listener.Start()
Write-Host "Listening on the following:"
Write-Host $listener.Prefixes

function Send-JsonResponse {
    param($response, $data, $status = 200)
    $json = ConvertTo-Json $data -Compress -Depth 5
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $response.StatusCode = $status
    $response.ContentType = "application/json"
    $response.OutputStream.Write($bytes, 0, $bytes.Length)
}

function Get-ConsoleCompletion {
    param(
        [string]$Command,
        [int]$CursorPosition
    )
    $ps = [PowerShell]::Create($runspace)
    try {
        $completion = [System.Management.Automation.CommandCompletion]::CompleteInput(
            $Command,
            $CursorPosition,
            $null,
            $ps
        )
        @{
            ReplacementIndex  = $completion.ReplacementIndex
            ReplacementLength = $completion.ReplacementLength
            Matches           = @(
                $completion.CompletionMatches | Select-Object -Property @(
                    'CompletionText'
                    'ListItemText'
                    'ResultType'
                    'ToolTip'
                )
            )
        }
    }
    finally {
        $ps.Dispose()
    }
}

try {
    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.Open()

    while ($listener.IsListening) {
        $task = $listener.GetContextAsync()
        while (-not $task.IsCompleted) {
            Start-Sleep -Milliseconds 100
        }

        $context = $task.GetAwaiter().GetResult()
        $request = $context.Request
        $response = $context.Response

        if ($request.HttpMethod -eq 'POST' -and $request.Url.AbsolutePath -eq '/api/complete') {
            $reader = [System.IO.StreamReader]::new($request.InputStream, $request.ContentEncoding)
            try {
                $body = $reader.ReadToEnd() | ConvertFrom-Json -ErrorAction Stop
                $data = Get-ConsoleCompletion -Command $body.Command -CursorPosition $body.CursorPosition
                Send-JsonResponse $response $data
            }
            catch {
                Send-JsonResponse $response @{ Error = $_.ToString() } 500
                Write-Host $_.ToString() -ForegroundColor Red
            }
            finally {
                $reader.Dispose()
            }
        }
        elseif ($request.HttpMethod -eq 'GET' -and $request.Url.AbsolutePath -eq '/') {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($html)
            $response.ContentType = "text/html"
            $response.StatusCode = 200
            $response.OutputStream.Write($bytes, 0, $bytes.Length)
        }
        elseif ($request.HttpMethod -eq 'POST' -and $request.Url.AbsolutePath -eq '/') {
            $reader = New-Object IO.StreamReader $request.InputStream, $request.ContentEncoding
            $command = $reader.ReadToEnd()
            $reader.Close()
            try {
                $ps = [PowerShell]::Create($runspace)
                $ps.AddScript($command, $false) | Out-Null
                $invocation = $ps.BeginInvoke()

                while (-not $invocation.IsCompleted) {
                    Start-Sleep -Milliseconds 50
                }
                $result = $ps.EndInvoke($invocation)

                # Collect output, errors, and info messages
                $output = ($result | Out-String)
                $data = @{
                    Output      = $output
                    Error       = @($ps.Streams.Error | ForEach-Object ToString)
                    Warning     = @($ps.Streams.Warning | ForEach-Object Message)
                    Verbose     = @($ps.Streams.Verbose | ForEach-Object Message)
                    Debug       = @($ps.Streams.Debug | ForEach-Object Message)
                    Information = @($ps.Streams.Information | ForEach-Object MessageData)
                    Progress    = @($ps.Streams.Progress)
                    State       = $ps.InvocationStateInfo.State.ToString()
                }
                if ($data.Error.Count -gt 0) {
                    Write-Host "Error in command: $command" -ForegroundColor Red
                    Write-Host $errMsgs -ForegroundColor Red
                }
                if ($data.Output.Length -gt 0) {
                    Write-Host "Output from command $command" -ForegroundColor Green
                }
                Send-JsonResponse $response $data
            }
            catch {
                $err = $_ | Out-String
                Send-JsonResponse $response @{ error = $err } 500
            }
            finally {
                if ($ps.InvocationStateInfo.State -eq 'Running') {
                    $ps.Stop()
                }
                $ps.Dispose()
            }
        }
        else {
            $response.StatusCode = 405
        }
        $response.OutputStream.Close()
    }
}
finally {
    $listener.Close()
    $runspace.Close()
    Write-Host 'Listener closed.'
}
