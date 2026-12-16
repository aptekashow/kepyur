#!/usr/bin/env bash
# The web version: libusb (Emscripten/WebUSB backend) -> kepyur.{js,wasm}, the page (web/app) -> the site in build/web/site.
# Run inside nix-shell (or nix-shell --arg web true). Serve it locally with: node web/serve.mjs
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=$ROOT/build/web
export EM_CACHE=${EM_CACHE:-$OUT/emcache}
tool() { command -v "${KEPYUR_MIPS_PREFIX:-mipsel-unknown-linux-gnu-}$1" || command -v "mipsel-linux-gnu-$1"; }

emcmake cmake -S "$ROOT/web/libusb" -B "$OUT/libusb" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DLIBUSB_SRC="$ROOT/third_party/libusb" -DWSDR_EXC_FLAGS="-fwasm-exceptions;-pthread" \
  -DCMAKE_INSTALL_PREFIX="$OUT/prefix" >/dev/null
cmake --build "$OUT/libusb"
cmake --install "$OUT/libusb" >/dev/null

# devourer finds libusb with pkg-config; emcmake passes EM_PKG_CONFIG_PATH on, and nix's pkg-config wrapper reads
# its per-platform variable instead of PKG_CONFIG_PATH
EM_PKG_CONFIG_PATH=$OUT/prefix/lib/pkgconfig PKG_CONFIG_PATH_x86_64_unknown_linux_gnu=$OUT/prefix/lib/pkgconfig \
  emcmake cmake -S "$ROOT/web" -B "$OUT/wasm" -G Ninja -DCMAKE_BUILD_TYPE=Release -DLIBUSB_PREFIX="$OUT/prefix" \
  -DMIPS_AS="$(tool as)" -DMIPS_LD="$(tool ld)" -DMIPS_OBJCOPY="$(tool objcopy)" >/dev/null
cmake --build "$OUT/wasm" --target kepyur

# the page (web/app, Svelte) into $OUT/site; the radio (worker.js, wsdr_bulkin.js, kepyur.js, kepyur.wasm) under r/BUILD/: a URL per
# build, so a cache or CDN can never pair one build's kepyur.js with another's wasm
export KEPYUR_BUILD=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo dev)
BUILD=$KEPYUR_BUILD
npm ci --prefix "$ROOT/web/app" --no-audit --no-fund
npm run build --prefix "$ROOT/web/app"
mkdir -p "$OUT/site/r/$BUILD"
mv "$OUT/site/worker.js" "$OUT/site/r/$BUILD/"
cp "$OUT/wasm/kepyur.js" "$OUT/wasm/kepyur.wasm" "$ROOT/third_party/wifi-sdr/web/site/wsdr_bulkin.js" "$OUT/site/r/$BUILD/"
echo "export const BUILD = '$BUILD';" >"$OUT/site/build.js"
# the service worker: its cache is named by the build (and a new sw.js per deploy is how browsers find the update);
# it caches every file of the site for offline use
sed -i "s/__KEPYUR_BUILD__/$BUILD/" "$OUT/site/sw.js"
(cd "$OUT/site" && find . -type f ! -name precache.json ! -name sw.js ! -name '*.LICENSE' | sed 's|^\./||' | sort |
  node -e 'const f = require("fs").readFileSync(0, "utf8").trim().split("\n"); process.stdout.write(JSON.stringify({ build: process.argv[1], files: ["./", ...f] }))' "$BUILD") >"$OUT/site/precache.json"
ls -la "$OUT/site"

# Windows one-click launcher for the downloaded site artifact (no Node.js or Python required).
cat >"$OUT/site/START-KEPYUR.bat" <<'BAT'
@echo off
title Kepyur - local launcher
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0serve.ps1"
if errorlevel 1 pause
BAT

cat >"$OUT/site/serve.ps1" <<'PS1'
$ErrorActionPreference = 'Stop'
$root = [System.IO.Path]::GetFullPath($PSScriptRoot) + [System.IO.Path]::DirectorySeparatorChar
$prefix = 'http://127.0.0.1:8080/'
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($prefix)

$mime = @{
  '.html'='text/html; charset=utf-8'; '.js'='text/javascript; charset=utf-8'
  '.mjs'='text/javascript; charset=utf-8'; '.wasm'='application/wasm'
  '.json'='application/json; charset=utf-8'; '.css'='text/css; charset=utf-8'
  '.svg'='image/svg+xml'; '.png'='image/png'; '.jpg'='image/jpeg'
  '.jpeg'='image/jpeg'; '.webp'='image/webp'; '.ico'='image/x-icon'
  '.woff'='font/woff'; '.woff2'='font/woff2'; '.ttf'='font/ttf'
  '.map'='application/json'; '.txt'='text/plain; charset=utf-8'
}

try {
  $listener.Start()
  Write-Host ''
  Write-Host 'Kepyur is ready:' -ForegroundColor Green
  Write-Host 'http://127.0.0.1:8080/' -ForegroundColor Cyan
  Write-Host 'Keep this window open while using Kepyur.'
  Write-Host 'Press Ctrl+C to stop.'
  Start-Process 'http://127.0.0.1:8080/'
  while ($listener.IsListening) {
    $context = $listener.GetContext()
    try {
      $response = $context.Response
      $response.Headers['Cross-Origin-Opener-Policy'] = 'same-origin'
      $response.Headers['Cross-Origin-Embedder-Policy'] = 'require-corp'
      $response.Headers['Cross-Origin-Resource-Policy'] = 'same-origin'
      $response.Headers['Cache-Control'] = 'no-store'

      $relative = [Uri]::UnescapeDataString($context.Request.Url.AbsolutePath.TrimStart('/'))
      if ([string]::IsNullOrWhiteSpace($relative)) { $relative = 'index.html' }
      $candidate = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($root, $relative))
      if (-not $candidate.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) -or -not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
        $response.StatusCode = 404
        $bytes = [System.Text.Encoding]::UTF8.GetBytes('404 Not Found')
        $response.ContentType = 'text/plain; charset=utf-8'
      } else {
        $bytes = [System.IO.File]::ReadAllBytes($candidate)
        $ext = [System.IO.Path]::GetExtension($candidate).ToLowerInvariant()
        if ($mime.ContainsKey($ext)) { $response.ContentType = $mime[$ext] } else { $response.ContentType = 'application/octet-stream' }
      }
      $response.ContentLength64 = $bytes.Length
      $response.OutputStream.Write($bytes, 0, $bytes.Length)
      $response.OutputStream.Close()
    } catch {
      try { $context.Response.StatusCode = 500; $context.Response.Close() } catch {}
      Write-Warning $_.Exception.Message
    }
  }
} catch {
  Write-Host ('Could not start local server: ' + $_.Exception.Message) -ForegroundColor Red
  Write-Host 'If port 8080 is busy, close the other local server and try again.'
  exit 1
} finally {
  if ($listener.IsListening) { $listener.Stop() }
  $listener.Close()
}
PS1

echo "Windows launcher added to $OUT/site"
