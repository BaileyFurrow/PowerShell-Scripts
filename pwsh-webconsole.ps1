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
    [ ] Stream handling
    [ ] Cmdlet history
    [ ] Concurrent HTTP request handling
    [ ] **Tab completion**
    [ ] HTTP routing
    [ ] Streaming cmdlet output
    [ ] Script params
    [ ] Interactive host
#>


Add-Type -AssemblyName System.Net.HttpListener

$html = @"
<!DOCTYPE html>
<html>
<head>
  <title>PowerShell Web Host</title>
  <meta charset="UTF-8">
  <style>
    body { font-family: monospace; background: #222; color: #ddd; }
    #cmd { width: 90%; font-family: monospace; font-size: 1em; background: #222; color: #fff; border: 1px solid #444; border-radius: 4px; padding: 0.5em;}
    #run { font-size: 1em; background: #444; color: #fff; border: none; border-radius: 4px; padding: 0.5em 1em; margin-left: 0.5em;}
    #output { white-space: pre-wrap; background: #111; color: #0f0; padding: 1em; border-radius: 6px; margin-top: 1em; min-height: 4em; }
    #output.error { color: #fff; background: #330000; border: 1px solid #800; }
    #container { max-width: 700px; margin: auto; margin-top: 3em; }
    .token.operator { color: #ffcb6b; }
    .token.keyword { color: #82aaff; }
    .token.string { color: #c3e88d; }
    .token.number { color: #f78c6c; }
    .token.comment { color: #616161; font-style: italic; }
    code[class*="language-"], pre[class*="language-"] {
      background: none !important;
      color: inherit;
      font-family: inherit;
      font-size: 1em;
      line-height: inherit;
    }
  </style>
  <link href="https://cdn.jsdelivr.net/npm/prismjs@1.29.0/themes/prism-tomorrow.min.css" rel="stylesheet"/>
</head>
<body>
  <div id="container">
    <h2>PowerShell Web Host</h2>
    <input id="cmd" type="text" autocomplete="off" autofocus placeholder="Enter PowerShell command">
    <button id="run">Run</button>
    <pre><code id="preview" class="language-powershell"></code></pre>
    <div id="output"></div>
  </div>
  <script src="https://cdn.jsdelivr.net/npm/prismjs@1.29.0/prism.min.js"></script>
  <script src="https://cdn.jsdelivr.net/npm/prismjs@1.29.0/components/prism-powershell.min.js"></script>
  <script>
    const cmdBox = document.getElementById('cmd');
    const outputBox = document.getElementById('output');
    const previewBox = document.getElementById('preview');
    const runBtn = document.getElementById('run');

    function updatePreview() {
      previewBox.textContent = cmdBox.value;
      Prism.highlightElement(previewBox);
    }
    cmdBox.addEventListener('input', updatePreview);
    updatePreview();

    function runCmd() {
      outputBox.className = "";
      outputBox.textContent = "Running...";
      fetch("/", {
        method: "POST",
        headers: { "Content-Type": "text/plain" },
        body: cmdBox.value
      })
      .then(r => r.json())
      .then(obj => {
        if (obj.error) {
          outputBox.className = "error";
          outputBox.textContent = obj.error;
        } else {
          outputBox.className = "";
          outputBox.textContent = obj.output;
        }
      })
      .catch(e => {
        outputBox.className = "error";
        outputBox.textContent = "Error: " + e;
      });
    }
    runBtn.onclick = runCmd;
    cmdBox.addEventListener("keydown", function(e) {
      if (e.key === "Enter") runCmd();
    });
  </script>
</body>
</html>
"@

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
    $json = ConvertTo-Json $data -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $response.StatusCode = $status
    $response.ContentType = "application/json"
    $response.OutputStream.Write($bytes, 0, $bytes.Length)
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

        if ($request.HttpMethod -eq 'GET') {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($html)
            $response.ContentType = "text/html"
            $response.StatusCode = 200
            $response.OutputStream.Write($bytes, 0, $bytes.Length)
        }
        elseif ($request.HttpMethod -eq 'POST') {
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
                $errMsgs = ($ps.Streams.Error | ForEach-Object { $_.ToString() }) -join "`n"
                if ($errMsgs) {
                    Write-Host "Error in command: $command" -ForegroundColor Red
                    Write-Host $errMsgs -ForegroundColor Red
                    Send-JsonResponse $response @{ error = $errMsgs }
                }
                else {
                    Write-Host "Successfully ran command: $command" -ForegroundColor Green
                    Send-JsonResponse $response @{ output = $output }
                }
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
