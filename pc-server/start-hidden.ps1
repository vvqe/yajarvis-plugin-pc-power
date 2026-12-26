$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'server.js'
$node = (Get-Command node.exe -ErrorAction SilentlyContinue).Source
if (-not $node) { throw 'node.exe не найден. Установите Node.js LTS: https://nodejs.org/' }
if (-not (Test-Path $script)) { throw "server.js не найден: $script" }
Start-Process -FilePath $node -ArgumentList ('"' + $script + '"') -WorkingDirectory $PSScriptRoot -WindowStyle Hidden
