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
    body {
      font-family: monospace;
      background: #222;
      color: #ddd;
    }
    /*
    #cmd {
      width: 90%;
      font-family: monospace;
      font-size: 1em;
      background: #222;
      color: #fff;
      border: 1px solid #444;
      border-radius: 4px;
      padding: 0.5em;
    }
    */
    /* New editor CSS */
    #commandBar {
      display: flex;
      align-items: stretch;
    }
    #editor {
      position: relative;
      flex: 1;
      min-width: 0;
      background: #222;
      border: 1px solid #444;
      border-radius: 4px;
    }
    #editor:focus-within {
      border-color: #888;
    }
    #editor #cmd, #editor #highlight {
      box-sizing: border-box;
      width: 100%;
      margin: 0;
      padding: 0.5em;
      border: none;
      font: 1em/1.5 monospace;
      letter-spacing: normal;
      white-space: pre !important;
      text-shadow: none;
      font-variant-ligatures: none;
    }
    #editor #cmd {
      position: relative;
      z-index: 1;
      background: transparent;
      color: transparent;
      caret-color: #fff;
      outline: none;
    }
    #cmd::placeholder {
      color: #888;
    }
    #editor #highlight {
      position: absolute;
      inset: 0;
      overflow: hidden;
      pointer-events: none;
      color: #fff;
    }
    #highlight #preview {
      font: inherit;
      letter-spacing: inherit;
      white-space: pre !important;
      text-shadow: none;
    }
    #highlight .token {
      font-weight: normal;
      font-style: normal;
      text-shadow: none;
    }
    /* /New editor CSS */
    #run {
      font-size: 1em;
      background: #444;
      color: #fff;
      border: none;
      border-radius: 4px;
      padding: 0.5em 1em;
      margin-left: 0.5em;
    }
    #output, #otherStreams > div {
      white-space: pre-wrap;
      background: #111;
      color: #0f0;
      padding: 1em;
      border-radius: 6px;
      margin-top: 1em;
      min-height: 4em;
    }
    #otherStreams > div {
      display: none;
    }
    .label {
      font-family: Arial sans-serif;
      border-bottom: 1px solid white;
      font-size: 0.75rem;
      margin-bottom: 1rem;
      width: 25%;
    }
    #otherStreams .error {
      color: #fff;
      background: #300;
      border: 1px solid #800;
    }
    #otherStreams .warning {
      color: #fff;
      background: #330;
      border: 1px solid #880;
    }
    #otherStreams .verbose {
      color: #fff;
      background: #333;
      border: 1px solid #888;
    }
    #otherStreams .debug {
      color: #fff;
      background: #030;
      border: 1px solid #080;
    }
    #otherStreams .information {
      color: #fff;
      background: #003;
      border: 1px solid #008;
    }
    #otherStreams .progress {
      color: #fff;
      background: #303;
      border: 1px solid #808;
    }
    #container {
      max-width: 700px;
      margin: auto;
      margin-top: 3em;
    }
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
      white-space: pre-wrap !important;
    }
  </style>
  <link href="https://cdn.jsdelivr.net/npm/prismjs@1.29.0/themes/prism-tomorrow.min.css" rel="stylesheet"/>
</head>

<body>
  <div id="container">
    <h2>PowerShell Web Host</h2>
    <!--
    <input id="cmd" type="text" spellcheck="false" autocomplete="off" autofocus placeholder="Enter PowerShell command">
    <button id="run">Run</button>
    <pre><code id="preview" class="language-powershell"></code></pre>
    -->
    <div id="commandBar">
      <div id="editor">
        <pre id="highlight" aria-hidden="true"><code id="preview" class="language-powershell"></code></pre>
        <input id="cmd" type="text" spellcheck="false" autocomplete="off" autofocus aria-label="PowerShell command" placeholder="Enter PowerShell command.">
      </div>
      <button id="run">Run</button>
    </div>
    <div id="otherStreams">
      <div class="error"><div class="label">Error</div><div class="content"></div></div>
      <div class="warning"><div class="label">Warning</div><div class="content"></div></div>
      <div class="verbose"><div class="label">Verbose</div><div class="content"></div></div>
      <div class="debug"><div class="label">Debug</div><div class="content"></div></div>
      <div class="information"><div class="label">Information</div><div class="content"></div></div>
      <div class="progress"><div class="label">Progress</div><div class="content"></div></div>
    </div>
    <div id="output"><div class="label">Output</div><div class="content"></div></div>
  </div>
  <script src="https://cdn.jsdelivr.net/npm/prismjs@1.29.0/prism.min.js"></script>
  <script src="https://cdn.jsdelivr.net/npm/prismjs@1.29.0/components/prism-powershell.min.js"></script>
  <script>
    const cmdBox = document.getElementById('cmd');
    const outputBox = document.getElementById('output');
    const otherStreamsBox = document.getElementById('otherStreams');
    const errorBox = otherStreamsBox.querySelector('.error');
    const warningBox = otherStreamsBox.querySelector('.warning');
    const verboseBox = otherStreamsBox.querySelector('.verbose');
    const debugBox = otherStreamsBox.querySelector('.debug');
    const informationBox = otherStreamsBox.querySelector('.information');
    const progressBox = otherStreamsBox.querySelector('.progress');
    const previewBox = document.getElementById('preview');
    const runBtn = document.getElementById('run');

    const highlightBox = document.getElementById('highlight');

    function syncScroll() {
      highlightBox.scrollLeft = cmdBox.scrollLeft;
    }

    function updatePreview() {
      previewBox.textContent = cmdBox.value;
      Prism.highlightElement(previewBox);
      syncScroll();
    }
    cmdBox.addEventListener('input', updatePreview);
    cmdBox.addEventListener('scroll', syncScroll);
    cmdBox.addEventListener('keyup', syncScroll);
    cmdBox.addEventListener('click', syncScroll);
    updatePreview();

    function runCmd() {
      otherStreamsBox.querySelectorAll(':scope > div').forEach(elem => { elem.style.display = 'none' });
      outputBox.querySelector('.content').textContent = "Running...";
      fetch("/", {
        method: "POST",
        headers: { "Content-Type": "text/plain" },
        body: cmdBox.value
      })
      .then(r => r.json())
      .then(obj => {
        if (obj.Error.length > 0) {
          errorBox.querySelector('.content').textContent = obj.Error;
          errorBox.style.display = 'block';
        }
        if (obj.Warning.length > 0) {
          warningBox.querySelector('.content').textContent = obj.Warning;
          warningBox.style.display = 'block';
        }
        if (obj.Verbose.length > 0) {
          verboseBox.querySelector('.content').textContent = obj.Verbose;
          verboseBox.style.display = 'block';
        }
        if (obj.Debug.length > 0) {
          debugBox.querySelector('.content').textContent = obj.Debug;
          debugBox.style.display = 'block';
        }
        if (obj.Information.length > 0) {
          informationBox.querySelector('.content').textContent = obj.Information;
          informationBox.style.display = 'block';
        }
        if (obj.Progress.length > 0) {
          progressBox.querySelector('.content').textContent = obj.Progress;
          progressBox.style.display = 'block';
        }
        if (obj.Output.length > 0) {
          outputBox.querySelector('.content').textContent = obj.Output;
        } else {
          outputBox.querySelector('.content').textContent = '';
        }
      })
      .catch(e => {
        errorBox.querySelector('.content').textContent = "Error: " + e;
        errorBox.style.display = 'block';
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
