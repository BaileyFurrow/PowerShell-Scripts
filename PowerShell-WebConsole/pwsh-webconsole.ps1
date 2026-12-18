<#
.SYNOPSIS
    Starts the PowerShell web console on this device.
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
        Set the single username and password accepted by HTTP Basic authentication.
    #>
    [Parameter(Mandatory, ParameterSetName = 'BasicAuth')]
    [PSCredential] $Credential,

    <#
        Reserved for Windows Basic authentication, which is not implemented.
    #>
    [Parameter(Mandatory, ParameterSetName = 'BasicWinAuth')]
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
$authMode = $PSCmdlet.ParameterSetName
$realm = 'PowerShell Web Console'

function Get-ConsolePasswordHash {
    param([securestring] $Password, [byte[]] $Salt)
    $plaintext = $Password | ConvertFrom-SecureString -AsPlainText
    return , ([System.Security.Cryptography.Rfc2898DeriveBytes]::Pbkdf2(
            $plaintext,
            $Salt,
            600000,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            32
        ))
}

function Test-BasicCredential {
    param([System.Net.HttpListenerBasicIdentity] $Identity)

    if (-not $Identity) { return $false }
    $ssPassword = ConvertTo-SecureString -String $Identity.Password -AsPlainText -Force
    $hash = Get-ConsolePasswordHash -Password $ssPassword -Salt $salt
    $matchesPassword = [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals(
        $hash, $pwdHash
    )
    return $Identity.Name -ceq $basicUsername -and $matchesPassword
}

function Test-ConsoleAuthorization {
    param(
        [System.Net.HttpListenerContext] $Context
    )
    $identity = $Context.User.Identity
    switch ($authMode) {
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

function Read-ConsoleBody {
    param([System.Net.HttpListenerRequest] $Request)

    $reader = [System.IO.StreamReader]::new($Request.InputStream, $Request.ContentEncoding)
    try {
        return $reader.ReadToEnd()
    }
    finally {
        $reader.Dispose()
    }
}

function Send-JsonResponse {
    param($Response, $Data, [int] $Status = 200)

    $json = ConvertTo-Json -InputObject $Data -Compress -Depth 5
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $Response.StatusCode = $Status
    $Response.ContentType = 'application/json'
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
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

function Invoke-ConsoleCommand {
    param([string] $Command)

    $ps = [PowerShell]::Create($runspace)
    try {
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
        if ($data.Error.Count) {
            Write-Host $data.Error -ForegroundColor Red
        }
        if ($data.Output.Length) {
            Write-Host "Output from command $Command" -ForegroundColor Green
        }
        return $data
    }
    finally {
        $ps.Dispose()
    }
}

function Invoke-ConsoleRequest {
    param([System.Net.HttpListenerContext] $Context)

    $request = $Context.Request
    $response = $Context.Response
    $path = $request.Url.AbsolutePath

    if (-not (Test-ConsoleAuthorization -Context $Context)) {
        if ($authMode -eq 'BasicAuth') {
            $response.StatusCode = 401
            $response.Headers['WWW-Authenticate'] = 'Basic realm="{0}"' -f $realm
        }
        else {
            $response.StatusCode = 403
        }
        return
    }

    if ($request.HttpMethod -eq 'GET' -and $path -eq '/') {
        $response.ContentType = 'text/html; charset=utf-8'
        $response.ContentLength64 = $htmlBytes.Length
        $response.Headers['Cache-Control'] = 'private, max-age=3600'
        $response.OutputStream.Write($htmlBytes, 0, $htmlBytes.Length)
        return
    }

    if ($request.HttpMethod -ne 'POST') {
        $response.StatusCode = 405
        return
    }
    if ($request.Headers['X-PowerShell-WebConsole'] -cne 'true') {
        $response.StatusCode = 403
        return
    }

    try {
        switch ($path) {
            '/api/complete' {
                $body = Read-ConsoleBody -Request $request | ConvertFrom-Json -ErrorAction Stop
                $data = Get-ConsoleCompletion -Command $body.Command -CursorPosition $body.CursorPosition
            }
            '/' {
                $data = Invoke-ConsoleCommand -Command (Read-ConsoleBody -Request $request)
            }
            default {
                $response.StatusCode = 405
                return
            }
        }
    }
    catch {
        Send-JsonResponse -Response $response -Data @{ Error = $_.ToString() } -Status 500
        return
    }
    Send-JsonResponse -Response $response -Data $data
}

switch ($authMode) {
    'BasicAuth' {
        $scheme = [System.Net.AuthenticationSchemes]::Basic
        $basicUsername = $Credential.UserName
        $ssPassword = ConvertTo-SecureString -String $Credential.GetNetworkCredential().Password -AsPlainText -Force
        $salt = [System.Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
        $pwdHash = Get-ConsolePasswordHash -Password $ssPassword -Salt $salt
        $Credential = $null
    }
    'WinAuth' {
        if (-not $IsWindows) {
            throw 'Windows authentication requires Windows.'
        }
        if (-not ($AllowedUsers.Count -or $AllowedGroups.Count)) {
            throw 'Specify at least one authorized user or group.'
        }
        $scheme = [System.Net.AuthenticationSchemes]::Ntlm
    }
    default {
        throw "Authentication mode '$authMode' is not implemented."
    }
}

$htmlBytes = [System.IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'index.html'))
$listener = [System.Net.HttpListener]::new()
$runspace = $null
try {
    $listener.AuthenticationSchemes = $scheme
    $listener.Realm = $realm
    $hostname = [System.Net.Dns]::GetHostName().ToLowerInvariant()
    $listener.Prefixes.Add("http://localhost:$Port/")
    $listener.Prefixes.Add("http://${hostname}:$Port/")
    $addressList = [System.Net.Dns]::GetHostEntry($hostname).AddressList |
        Where-Object AddressFamily -EQ 'InterNetwork'
    foreach ($address in $addressList) {
        $fqdn = [System.Net.Dns]::GetHostEntry($address.IPAddressToString).HostName.ToLowerInvariant()
        $listener.Prefixes.Add("http://${fqdn}:$Port/")
    }

    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.Open()
    $listener.Start()
    Write-Host "Using $authMode authentication."
    Write-Host "Listening on the following:"
    Write-Host $listener.Prefixes

    while ($listener.IsListening) {
        # Poll so Ctrl+C can interrupt the wait.
        $task = $listener.GetContextAsync()
        while (-not $task.IsCompleted) {
            Start-Sleep -Milliseconds 100
        }

        $context = $task.GetAwaiter().GetResult()
        try {
            Invoke-ConsoleRequest -Context $context
        }
        catch {
            Write-Warning $_.Exception.Message
        }
        finally {
            $context.Response.Close()
        }
    }
}
finally {
    $listener.Close()
    if ($runspace) {
        $runspace.Dispose()
    }
    Write-Host 'Listener closed.'
}
