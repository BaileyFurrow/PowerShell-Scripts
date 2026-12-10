<#
.SYNOPSIS
    Launces web server on this device to remotely run Powershell cmdlets.
.DESCRIPTION
    Using the HTTPListener class, runs a mini web server that allows other devices to remotely run PowerShell
    cmdlets on the host device. This is useful for running cmdlets that are tied to modules you do not want to
    distribute.
.NOTES
    Author: Bailey Furrow
    TODO
    [x] Authentication and ACL
    [x] Cross-origin protection
    [x] Dispose instances
    [x] Persistent runspace
    [x] Async cmdlet execution
    [x] Cmdlet cancel
    [x] Stream handling
    [x] Cmdlet history
    [ ] Concurrent HTTP request handling
    [x] **Tab completion**
    [-] HTTP routing (WIP)
    [x] Streaming cmdlet output
    [x] Script params
    [ ] Interactive host
#>

[CmdletBinding(DefaultParameterSetName = 'BasicAuth')]
param(
    # Run script as a job/daemon. Uses a named 'PSWebConsole' job. Stop service using `Stop-Job -Name PSWebConsole`
    [Parameter()]
    [Alias('Daemon')]
    [switch] $AsJob,

    # Port to host the web server on. 8080 by default.
    [Parameter()]
    [int] $Port = 8080,

    <#
        Custom credentials to provide to site to login. Only one set of credentials allowed.
        Windows only. Attempted use in non-Windows environments will return an error and the service will fail to
        start.
    #>
    [Parameter(Mandatory, ParameterSetName = 'BasicAuth')]
    [PSCredential] $Credential,

    <#
        Use HTTP basic authentication to authenticate against a Windows/AD account. Prompts for login credentials
        instead of using Kerberos/NTLM.
        Windows only. Attempted use in non-Windows environments will return an error and the service will fail to
        start.
    #>
    [Parameter(ParameterSetName = 'BasicWinAuth')]
    [switch] $UseBasicWindowsAuth,

    <#
        Specify a list of authorized Windows/AD users permitted to use service.
        Must be in 'DOMAIN\username' format. Uses pre-Windows 2000 usernames/SamAccountName.
        Windows only. Attempted use in non-Windows environments will return an error and the service will fail to
        start.
    #>
    [Parameter(ParameterSetName = 'WinAuth')]
    [Parameter(ParameterSetName = 'BasicWinAuth')]
    [string[]] $AllowedUsers = @(),

    <#
        Specify a list of authorized Windows/AD groups permitted to use service.
        Must be in 'DOMAIN\groupname' format. Uses pre-Windows 2000 groupnames/SamAccountName.
        Windows only. Attempted use in non-Windows environments will return an error and the service will fail to
        start.
    #>
    [Parameter(ParameterSetName = 'WinAuth')]
    [Parameter(ParameterSetName = 'BasicWinAuth')]
    [string[]] $AllowedGroups = @()
)

if ($AsJob) {
    $PSBoundParameters.Remove('AsJob') | Out-Null
    return Start-Job -Name 'PSWebConsole' -ScriptBlock {
        param($ScriptPath, $Parameters)
        & $ScriptPath @Parameters
    } -ArgumentList $PSCommandPath, $PSBoundParameters
}

Add-Type -AssemblyName System.Net.HttpListener
$html = Get-Content "$PSScriptRoot/index.html" -ErrorAction Stop

$hostname = [System.Net.Dns]::GetHostName().ToLowerInvariant()
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://localhost:$Port/")
$listener.Prefixes.Add("http://${hostname}:$Port/")
$addressList = [System.Net.Dns]::GetHostEntry($hostname).AddressList |
    Where-Object AddressFamily -EQ 'InterNetwork'
foreach ($address in $addressList) {
    $fqdn = [System.Net.Dns]::GetHostEntry($address.IPAddressToString).HostName.ToLowerInvariant()
    $listener.Prefixes.Add("http://${fqdn}:$Port/")
}

switch ($PSCmdlet.ParameterSetName) {
    'BasicAuth' {
        # if (-not $Credential) {
        #     $Credential = Get-Credential -Message 'Set web console credentials'
        # }
        if (-not $Credential) {
            throw 'Credentials required for basic authentication.'
        }
        $listener.AuthenticationSchemes = [System.Net.AuthenticationSchemes]::Basic
        $listener.Realm = 'PowerShell Web Console'
    }

    'WinAuth' {
        if (-not $IsWindows) {
            throw 'Windows credentials requires Windows. Duh.'
        }
        if (-not ($AllowedUsers.Count -or $AllowedGroups.Count)) {
            throw 'At elast one authorized user or group must be specified.'
        }
        $listener.AuthenticationSchemes = [System.Net.AuthenticationSchemes]::Ntlm
    }
}
if ($PSCmdlet.ParameterSetName -eq 'BasicAuth') {
    $basicUsername = $Credential.UserName
    $salt = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
    $pwdHash = [System.Security.Cryptography.Rfc2898DeriveBytes]::Pbkdf2(
        $Credential.GetNetworkCredential().Password,
        $salt,
        600000,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256,
        32
    )
    $Credential = $null
}
function Test-BasicCredential {
    param(
        [System.Net.HttpListenerBasicIdentity] $Identity
    )
    if (-not $Identity) {
        return false
    }
    $hash = [System.Security.Cryptography.Rfc2898DeriveBytes]::Pbkdf2(
        $Identity.Password,
        $salt,
        600000,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256,
        32
    )
    $pwdMatches = [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals(
        $hash,
        $pwdHash
    )
    return ($Identity.Name -ceq $basicUsername -and $pwdMatches)
}
function Test-ConsoleAuthorization {
    param(
        [System.Net.HttpListenerContext] $Context
    )
    $identity = $Context.User.Identity
    switch ($PSCmdlet.ParameterSetName) {
        'BasicAuth' {
            $isBasicId = $identity -is [System.Net.HttpListenerBasicIdentity]
            return $isBasicId -and (Test-BasicCredential -Identity $identity)
        }
        'WinAuth' {
            if (-not $identity.IsAuthenticated) {
                return $false
            }
            if ($AllowedUsers -contains $identity.Name) {
                return $true
            }
            foreach ($group in $AllowedGroups) {
                if ($Context.User.IsInRole($group)) {
                    return $true
                }
            }
            return $false
        }
    }
    return $false
}

$listener.Start()
Write-Host "Using $($PSCmdlet.ParameterSetName) authentication."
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

        if (-not (Test-ConsoleAuthorization -Context $context)) {
            if ($PSCmdlet.ParameterSetName -eq 'BasicAuth') {
                $response.StatusCode = 401
                $response.Headers['WWW-Authenticate'] = 'Basic realm="PowerShell Web Console"'
            }
            else {
                $response.StatusCode = 403
            }
            $response.Close()
            continue
        }

        if ($request.HttpMethod -eq 'POST' -and $request.Headers['X-PowerShell-WebConsole'] -cne 'true') {
            $response.StatusCode = 403
            $response.Close()
            continue
        }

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
            $response.ContentType = "text/html; charset=utf-8"
            $response.ContentLength64 = $bytes.Length
            $response.Headers['Cache-Control'] = 'private, max-age=3600'
            $response.StatusCode = 200
            $response.OutputStream.Write($bytes, 0, $bytes.Length)
            $response.Close($bytes, $true)
            continue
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
