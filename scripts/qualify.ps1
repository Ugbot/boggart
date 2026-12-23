# scripts/qualify.ps1 -- qualify this checkout on Windows (BTEST-31).
#
#   powershell -ExecutionPolicy Bypass -File scripts\qualify.ps1 [new-build-dir]
#
# The Windows twin of scripts/qualify.sh: a fresh configure and build of every
# target in a directory that must not exist yet, then scripts/qualify/run.lua
# with the binary it built (full ctest with a JUnit report, a scripted agent
# session, Studio window interaction through ui-check when the Studio is
# built). The record goes to docs/research/qualification/; commit it and
# ticket every line under "Failures to ticket". Exit 0 only for "pass".
#
# Run it from a developer prompt where cmake, ctest, git and a C compiler are
# on PATH. Environment: QUALIFY_CMAKE_ARGS (extra configure arguments,
# space-separated), QUALIFY_JOBS, QUALIFY_STUDIO=off, QUALIFY_OUT_DIR,
# QUALIFY_NOTE (printed under "Environment").
param([string]$BuildDir)
$ErrorActionPreference = 'Stop'
$here = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $here
$sha = (git rev-parse --short=10 HEAD 2>$null)
if (-not $sha) { $sha = 'unknown' }
if (-not $BuildDir) { $BuildDir = Join-Path $here ("build-qualify-$sha-" + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) }
if (-not [System.IO.Path]::IsPathRooted($BuildDir)) { $BuildDir = Join-Path $here $BuildDir }
if (Test-Path $BuildDir) {
  Write-Error "qualify: $BuildDir exists; a qualification needs a fresh build directory"
  exit 2
}
foreach ($need in 'cmake', 'ctest', 'git') {
  if (-not (Get-Command $need -ErrorAction SilentlyContinue)) { Write-Error "qualify: needs $need"; exit 2 }
}
New-Item -ItemType Directory -Path $BuildDir | Out-Null
$log = Join-Path $BuildDir 'qualify-build.log'
$configure = @('-S', $here, '-B', $BuildDir, '-DCMAKE_BUILD_TYPE=Release')
# Ninja is single-config like the POSIX builds; without it the Visual Studio
# generator is multi-config and every step needs the configuration named.
$config = $null
if (Get-Command ninja -ErrorAction SilentlyContinue) { $configure = @('-G', 'Ninja') + $configure } else { $config = 'Release' }
if ($env:QUALIFY_CMAKE_ARGS) { $configure += $env:QUALIFY_CMAKE_ARGS -split ' ' | Where-Object { $_ } }
$build = @('--build', $BuildDir)
if ($config) { $build += @('--config', $config) }
$started = Get-Date
# Native commands write progress to stderr; with 'Stop' that would abort the
# script, so failures are judged by exit code alone.
$ErrorActionPreference = 'Continue'
& cmake @configure *> $log
$status = $LASTEXITCODE
if ($status -eq 0) { & cmake @build *>> $log; $status = $LASTEXITCODE }
$ErrorActionPreference = 'Stop'
$seconds = [int]((Get-Date) - $started).TotalSeconds
# The build writes boggart.exe at the repository root (as the README
# documents) unless it is a sanitizer build, which keeps it in the build tree.
$bin = Get-ChildItem -Path $BuildDir -Recurse -Filter 'boggart.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $bin -and (Test-Path (Join-Path $here 'boggart.exe'))) { $bin = Get-Item (Join-Path $here 'boggart.exe') }
if ($status -ne 0 -or -not $bin) {
  # No binary means run.lua cannot write the record, so the failed build is
  # recorded here, in the same place and shape.
  $out = if ($env:QUALIFY_OUT_DIR) { $env:QUALIFY_OUT_DIR } else { Join-Path $here 'docs\research\qualification' }
  New-Item -ItemType Directory -Force -Path $out | Out-Null
  $date = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')
  $record = Join-Path $out "$date-windows-$sha.md"
  $tail = (Get-Content $log -Tail 30) -join "`n"
  $full = (git rev-parse HEAD 2>$null)
  @(
    "# Windows qualification, $date", '',
    "Verdict: **fail**. Source ``$full``.", '',
    '## Failures to ticket', '',
    "- fresh build: exit $status after ${seconds}s; log $log -- ticket: ", '',
    'Last lines of the build log:', '', '```', $tail, '```'
  ) -join "`n" | Set-Content -Encoding utf8 $record
  Write-Error "qualify: fail (build); record written to $record" -ErrorAction Continue
  exit 1
}
$env:QUALIFY_SOURCE = $here
$env:QUALIFY_BUILD_DIR = $BuildDir
$env:QUALIFY_BIN = $bin.FullName
$env:QUALIFY_BUILD_SECONDS = "$seconds"
if ($config) { $env:QUALIFY_CONFIG = $config }
& $bin.FullName --eval (Join-Path $here 'scripts\qualify\run.lua')
exit $LASTEXITCODE
