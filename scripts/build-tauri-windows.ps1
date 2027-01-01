# scripts/build-tauri-windows.ps1 — 确定性 Windows Tauri 桌面装配与 PE32+ 审计流水线
#
# 顺序编排并校验 Windows Tauri 装配的五个阶段（对齐 Linux scripts/build-tauri-linux.sh）：
#   1. swift      : 以 /PDBALTPATH:%_PDB% 构建 DSCoreFFI.dll（禁止在 RSDS 调试目录嵌入本机绝对路径）
#   2. stage-ffi  : 调用 node app/scripts/stage-ffi-bundle.mjs --platform windows 暂存 DSCoreFFI.dll、
#                   7 个 VC++ CRT DLL 与传递非系统 Swift/ICU 运行库 DLL 并校验 SHA-256 清单
#   3. web        : 构建 app/web Vite 生产前端产物
#   4. cargo      : 构建 app/src-tauri 可执行文件（tauri/custom-protocol，附加 /PDBALTPATH:%_PDB%）并装配至 <OutDir>
#   5. verify     : 调用 node app/scripts/verify-windows-bundle.mjs（纯 Node PE32/PE32+ 解析器，零外部工具）
#                   审计 SHA-256、零未登记 DLL、全部导入闭包与 RSDS PDB 路径零开发者路径泄漏
#
# 用法：
#   pwsh -NoProfile -File scripts/build-tauri-windows.ps1 [参数]
#
# 参数：
#   -DryRun                  仅输出确定性执行计划（不执行构建、不写输出目录，默认计划仅含相对路径）
#   -VerifyOnly              跳过全部编译与暂存阶段，仅校验已有输出目录与目标 .exe
#   -Profile <debug|release> 构建档位（默认：release）
#   -OutDir <dir>            输出装配目录（默认：dist/tauri-windows-<profile>）
#   -FfiDir <dir>            覆盖 DSCoreFFI.dll 源目录（默认：.build/<profile>）
#   -CrtDir <dir>            覆盖 VC++ CRT 运行库源目录（默认由 vswhere.exe 动态定位或环境变量 MDS_WINDOWS_CRT_DIR）
#   -SwiftLibDir <dir>       覆盖 Windows Swift 运行库 DLL 目录（别名 -RuntimeLibDir 或环境变量 MDS_WINDOWS_SWIFT_LIB_DIR）
#   -Binary <path>           覆盖待审计 .exe 路径（默认：<OutDir>/matchsticks-driver-station.exe）
#   -SwiftBin <path>         覆盖 swift 可执行文件（或环境变量 MATCHSTICKS_DS_WINDOWS_SWIFT_BIN）
#   -SkipSwift               跳过 Swift DSCoreFFI 编译
#   -SkipWeb                 跳过 app/web Vite 前端构建
#   -SkipCargo               跳过 app/src-tauri Cargo 编译
#   -NoBundleSwiftRuntime    跳过收集额外非系统 Swift 运行库 DLL（仅用于离线单文件夹具调试）
#   -Json                    以机器可读 JSON 输出结果（stdout 仅输出单个 JSON 对象）
#   -Help                    显示本帮助
#
# 退出码：
#   0      全部所选阶段与校验通过（或 -DryRun / -Help）
#   1      构建阶段（swift / stage-ffi / web / cargo）或环境前置失败
#   2      命令行参数错误
#   10-17  verify-windows-bundle.mjs 透传的精确校验失败码（10=FFI/CRT/运行库缺失或未登记DLL 11=SHA-256不匹配
#          12=目标.exe无效 13=PE架构/格式不符 14=开发者路径泄漏 15=缺失DSCoreFFI导入 16=缺失非系统DLL 17=PE表损坏）

[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$VerifyOnly,
    [string]$Profile = "release",
    [string]$OutDir = "",
    [string]$FfiDir = "",
    [string]$CrtDir = "",
    [Alias("RuntimeLibDir")]
    [string]$SwiftLibDir = "",
    [string]$Binary = "",
    [string]$SwiftBin = "",
    [switch]$SkipSwift,
    [switch]$SkipWeb,
    [switch]$SkipCargo,
    [switch]$NoBundleSwiftRuntime,
    [switch]$Json,
    [switch]$Help
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path

function Show-Help {
    $lines = Get-Content -LiteralPath $PSCommandPath -Encoding UTF8
    foreach ($line in $lines) {
        if ($line -match '^\[CmdletBinding\(\)\]') { break }
        if ($line -match '^# ?(.*)$') {
            Write-Output $Matches[1]
        }
    }
}

function Emit-CliError {
    param(
        [string]$Code,
        [string]$Message
    )
    if ($Json) {
        $payload = [ordered]@{
            schemaVersion = 1
            ok            = $false
            mode          = "cli"
            exitCode      = 2
            errors        = @(
                [ordered]@{
                    code    = $Code
                    message = $Message
                }
            )
        }
        Write-Output ($payload | ConvertTo-Json -Depth 10)
    } else {
        [Console]::Error.WriteLine("build-tauri-windows.ps1: $Message")
    }
    exit 2
}

if ($Help) {
    Show-Help
    exit 0
}

if ($Profile -notin @("debug", "release")) {
    Emit-CliError -Code "INVALID_PROFILE" -Message "不支持的 -Profile 值：$Profile（仅支持 debug 或 release）"
}

if ([string]::IsNullOrWhiteSpace($SwiftBin)) {
    if (-not [string]::IsNullOrWhiteSpace($env:MATCHSTICKS_DS_WINDOWS_SWIFT_BIN)) {
        $SwiftBin = $env:MATCHSTICKS_DS_WINDOWS_SWIFT_BIN
    } else {
        $SwiftBin = "swift"
    }
}
if ([string]::IsNullOrWhiteSpace($SwiftLibDir) -and -not [string]::IsNullOrWhiteSpace($env:MDS_WINDOWS_SWIFT_LIB_DIR)) {
    $SwiftLibDir = $env:MDS_WINDOWS_SWIFT_LIB_DIR
}
if ([string]::IsNullOrWhiteSpace($CrtDir) -and -not [string]::IsNullOrWhiteSpace($env:MDS_WINDOWS_CRT_DIR)) {
    $CrtDir = $env:MDS_WINDOWS_CRT_DIR
}

if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = "dist/tauri-windows-$Profile"
}
if ([string]::IsNullOrWhiteSpace($FfiDir)) {
    $FfiDir = ".build/$Profile"
}

$OutDir = $OutDir.TrimEnd('\', '/')
$FfiDir = $FfiDir.TrimEnd('\', '/')
$ManifestPath = "$OutDir/ffi-bundle-manifest.windows.json"
$TargetBinary = if (-not [string]::IsNullOrWhiteSpace($Binary)) {
    $Binary
} else {
    "$OutDir/matchsticks-driver-station.exe"
}

$BundleSwiftRuntime = -not $NoBundleSwiftRuntime
if ($VerifyOnly) {
    $RunSwift = $false
    $RunStage = $false
    $RunWeb = $false
    $RunCargo = $false
    $Mode = "verify-only"
} else {
    $RunSwift = -not $SkipSwift
    $RunStage = $true
    $RunWeb = -not $SkipWeb
    $RunCargo = -not $SkipCargo
    $Mode = "build"
}
if ($DryRun) {
    $Mode = "dry-run"
}

$HostOs = if ([System.Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([System.Runtime.InteropServices.OSPlatform]::Windows)) {
    "Windows"
} elseif ([System.Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([System.Runtime.InteropServices.OSPlatform]::OSX)) {
    "Darwin"
} else {
    "Linux"
}

$SwiftCmdText = "$SwiftBin build -c $Profile --product DSCoreFFI -Xswiftc -static-stdlib -Xlinker /PDBALTPATH:%_PDB%"
$StageParts = @(
    "node app/scripts/stage-ffi-bundle.mjs --platform windows --ffi-dir $FfiDir"
)
if (-not [string]::IsNullOrWhiteSpace($CrtDir)) {
    $StageParts += "--crt-dir $CrtDir"
}
if ($BundleSwiftRuntime -and -not [string]::IsNullOrWhiteSpace($SwiftLibDir)) {
    $StageParts += "--runtime-lib-dir $SwiftLibDir"
}
$StageParts += "--out-dir $OutDir"
$StageCmdText = ($StageParts -join " ") + " && node app/scripts/stage-ffi-bundle.mjs --check --platform windows --out-dir $OutDir"
$WebCmdText = "npm --prefix app run build"
$CargoCmdText = if ($Profile -eq "release") {
    "cargo build --manifest-path app/src-tauri/Cargo.toml --release --features tauri/custom-protocol"
} else {
    "cargo build --manifest-path app/src-tauri/Cargo.toml --features tauri/custom-protocol"
}
$VerifyCmdText = "node app/scripts/verify-windows-bundle.mjs --binary $TargetBinary --bundle-dir $OutDir"

$StageStatus = [ordered]@{
    swift     = if ($RunSwift) { "planned" } else { "skipped" }
    stageFfi  = if ($RunStage) { "planned" } else { "skipped" }
    web       = if ($RunWeb) { "planned" } else { "skipped" }
    cargo     = if ($RunCargo) { "planned" } else { "skipped" }
    verify    = "planned"
}

$StagingData = $null
$VerifyData = $null
$PipelineErrCode = $null
$PipelineErrMsg = $null

function Emit-ReportJson {
    param(
        [bool]$Ok,
        [int]$ExitCode
    )
    $errorsList = @()
    if (-not [string]::IsNullOrWhiteSpace($PipelineErrCode)) {
        $errorsList += [ordered]@{
            code    = $PipelineErrCode
            message = $PipelineErrMsg
        }
    }
    if ($null -ne $VerifyData -and $null -ne $VerifyData.errors) {
        foreach ($e in $VerifyData.errors) {
            $errorsList += $e
        }
    } elseif ($null -ne $StagingData -and -not $StagingData.ok -and $null -ne $StagingData.errors) {
        foreach ($e in $StagingData.errors) {
            $errorsList += $e
        }
    }

    $payload = [ordered]@{
        schemaVersion = 1
        ok            = $Ok
        exitCode      = $ExitCode
        mode          = $Mode
        profile       = $Profile
        hostOs        = $HostOs
        flags         = [ordered]@{
            dryRun             = [bool]$DryRun
            verifyOnly         = [bool]$VerifyOnly
            skipSwift          = [bool]$SkipSwift
            skipWeb            = [bool]$SkipWeb
            skipCargo          = [bool]$SkipCargo
            bundleSwiftRuntime = [bool]$BundleSwiftRuntime
        }
        paths         = [ordered]@{
            outDir       = $OutDir
            ffiSourceDir = $FfiDir
            manifestPath = $ManifestPath
            binaryPath   = $TargetBinary
        }
        stages        = @(
            [ordered]@{ id = "swift"; status = $StageStatus.swift; command = $SwiftCmdText }
            [ordered]@{ id = "stage-ffi"; status = $StageStatus.stageFfi; command = $StageCmdText }
            [ordered]@{ id = "web"; status = $StageStatus.web; command = $WebCmdText }
            [ordered]@{ id = "cargo"; status = $StageStatus.cargo; command = $CargoCmdText }
            [ordered]@{ id = "verify"; status = $StageStatus.verify; command = $VerifyCmdText }
        )
        staging       = $StagingData
        verification  = $VerifyData
        errors        = $errorsList
    }
    Write-Output ($payload | ConvertTo-Json -Depth 12)
}

function Write-Info {
    param([string]$Message)
    if (-not $Json) {
        Write-Output $Message
    }
}

function Fail-Pipeline {
    param(
        [string]$Code,
        [int]$ExitCode,
        [string]$Message
    )
    $script:PipelineErrCode = $Code
    $script:PipelineErrMsg = $Message
    if ($Json) {
        Emit-ReportJson -Ok $false -ExitCode $ExitCode
    } else {
        [Console]::Error.WriteLine("build-tauri-windows.ps1: [$Code] $Message")
    }
    exit $ExitCode
}

function Resolve-WindowsCrtDir {
    if (-not [string]::IsNullOrWhiteSpace($CrtDir)) {
        return $CrtDir.TrimEnd('\', '/')
    }
    $pf86 = ${env:ProgramFiles(x86)}
    if ([string]::IsNullOrWhiteSpace($pf86)) { return "" }
    $vswhere = Join-Path $pf86 "Microsoft Visual Studio\Installer\vswhere.exe"
    if (-not (Test-Path -LiteralPath $vswhere)) { return "" }
    $vsInstall = (& $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | Select-Object -First 1)
    if ([string]::IsNullOrWhiteSpace($vsInstall)) { return "" }
    $redistRoot = Join-Path $vsInstall "VC\Redist\MSVC"
    if (-not (Test-Path -LiteralPath $redistRoot)) { return "" }
    $crtDirObj = Get-ChildItem -LiteralPath $redistRoot -Recurse -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -match '\\x64\\Microsoft\.VC\d+\.CRT$' -and $_.FullName -notmatch 'onecore' } |
        Select-Object -First 1
    if ($null -ne $crtDirObj) {
        return $crtDirObj.FullName
    }
    return ""
}

function Resolve-WindowsSwiftRuntimeDir {
    if (-not [string]::IsNullOrWhiteSpace($SwiftLibDir)) {
        return $SwiftLibDir.TrimEnd('\', '/')
    }
    if (-not [string]::IsNullOrWhiteSpace($env:SWIFT_RUNTIME_BIN) -and (Test-Path -LiteralPath (Join-Path $env:SWIFT_RUNTIME_BIN "swiftCore.dll"))) {
        return $env:SWIFT_RUNTIME_BIN.TrimEnd('\', '/')
    }
    $swiftCmd = Get-Command $SwiftBin -ErrorAction SilentlyContinue
    if ($null -ne $swiftCmd) {
        $swiftUsrDir = Split-Path (Split-Path $swiftCmd.Source -Parent) -Parent
        $toolchainDir = Split-Path $swiftUsrDir -Parent
        $toolchainName = (Split-Path $toolchainDir -Leaf).Split('+')[0]
        $installRoot = Split-Path (Split-Path $toolchainDir -Parent) -Parent
        $layoutRuntime = Join-Path $installRoot "Runtimes\$toolchainName\usr\bin"
        if (Test-Path -LiteralPath (Join-Path $layoutRuntime "swiftCore.dll")) {
            return $layoutRuntime
        }
    }
    return ""
}

if ($DryRun) {
    if ($Json) {
        Emit-ReportJson -Ok $true -ExitCode 0
    } else {
        Write-Output "== build-tauri-windows.ps1 [dry-run] profile=$Profile host=$HostOs =="
        Write-Output "  out-dir      : $OutDir"
        Write-Output "  ffi-source   : $FfiDir"
        Write-Output "  manifest     : $ManifestPath"
        Write-Output "  binary       : $TargetBinary"
        Write-Output "  stages:"
        Write-Output "    [1] swift     ($($StageStatus.swift)) : $SwiftCmdText"
        Write-Output "    [2] stage-ffi ($($StageStatus.stageFfi)) : $StageCmdText"
        Write-Output "    [3] web       ($($StageStatus.web)) : $WebCmdText"
        Write-Output "    [4] cargo     ($($StageStatus.cargo)) : $CargoCmdText"
        Write-Output "    [5] verify    ($($StageStatus.verify)) : $VerifyCmdText"
    }
    exit 0
}

if ($null -eq (Get-Command "node" -ErrorAction SilentlyContinue)) {
    Fail-Pipeline -Code "MISSING_NODE" -ExitCode 1 -Message "缺少 node（需要 Node.js >= 20）"
}

$WorkTmp = Join-Path ([System.IO.Path]::GetTempPath()) ("mds-build-tauri-windows-" + [System.Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $WorkTmp -Force | Out-Null

Push-Location $RepoRoot
try {
    # ---- Stage 1: Swift DSCoreFFI ----
    if ($RunSwift) {
        Write-Info "== [1/5] Swift DSCoreFFI ($Profile, relocatable /PDBALTPATH) =="
        if ($HostOs -ne "Windows") {
            $StageStatus.swift = "failed"
            Fail-Pipeline -Code "UNSUPPORTED_HOST_OS" -ExitCode 1 -Message "编译 Windows DSCoreFFI.dll 需要在 Windows 主机执行（当前宿主：$HostOs；离线调试请使用 -DryRun、-SkipSwift 或 -VerifyOnly）"
        }
        if ($null -eq (Get-Command $SwiftBin -ErrorAction SilentlyContinue)) {
            $StageStatus.swift = "failed"
            Fail-Pipeline -Code "MISSING_SWIFT" -ExitCode 1 -Message "找不到 swift 可执行文件：$SwiftBin"
        }
        $swiftArgs = @("build", "-c", $Profile, "--product", "DSCoreFFI", "-Xswiftc", "-static-stdlib", "-Xlinker", "/PDBALTPATH:%_PDB%")
        if ($Json) {
            & $SwiftBin @swiftArgs 1>&2
        } else {
            & $SwiftBin @swiftArgs
        }
        if ($LASTEXITCODE -ne 0) {
            $StageStatus.swift = "failed"
            Fail-Pipeline -Code "SWIFT_BUILD_FAILED" -ExitCode 1 -Message "swift build -c $Profile --product DSCoreFFI 失败"
        }
        $swiftBinPath = (& $SwiftBin build --show-bin-path -c $Profile | Select-Object -Last 1)
        if (-not [string]::IsNullOrWhiteSpace($swiftBinPath) -and (Test-Path -LiteralPath (Join-Path $swiftBinPath "DSCoreFFI.dll"))) {
            $FfiDir = $swiftBinPath
        }
        $StageStatus.swift = "passed"
    }

    # ---- Stage 2: Stage FFI + VC++ CRT + Swift runtime DLLs + SHA-256 manifest ----
    if ($RunStage) {
        Write-Info "== [2/5] Stage FFI, VC++ CRT & Swift runtime DLLs (stage-ffi-bundle.mjs --platform windows) =="
        $effectiveCrtDir = if ($HostOs -eq "Windows") { Resolve-WindowsCrtDir } else { $CrtDir }
        $effectiveSwiftLibDir = if ($BundleSwiftRuntime -and $HostOs -eq "Windows") { Resolve-WindowsSwiftRuntimeDir } elseif ($BundleSwiftRuntime) { $SwiftLibDir } else { "" }

        $stageArgs = @(
            "app/scripts/stage-ffi-bundle.mjs",
            "--platform", "windows",
            "--ffi-dir", $FfiDir,
            "--out-dir", $OutDir,
            "--json"
        )
        if (-not [string]::IsNullOrWhiteSpace($effectiveCrtDir)) {
            $stageArgs += @("--crt-dir", $effectiveCrtDir)
        }
        if ($BundleSwiftRuntime -and -not [string]::IsNullOrWhiteSpace($effectiveSwiftLibDir)) {
            $stageArgs += @("--runtime-lib-dir", $effectiveSwiftLibDir)
        }

        $stageRaw = (& node @stageArgs | Out-String)
        $stageRc = $LASTEXITCODE
        try { $StagingData = $stageRaw | ConvertFrom-Json } catch { $StagingData = $null }
        if ($stageRc -ne 0) {
            $StageStatus.stageFfi = "failed"
            if (-not $Json -and -not [string]::IsNullOrWhiteSpace($stageRaw)) {
                [Console]::Error.WriteLine($stageRaw)
            }
            Fail-Pipeline -Code "STAGE_FFI_FAILED" -ExitCode 1 -Message "stage-ffi-bundle.mjs 暂存失败（退出码 $stageRc）"
        }

        $checkRaw = (& node "app/scripts/stage-ffi-bundle.mjs" "--check" "--platform" "windows" "--out-dir" $OutDir "--json" | Out-String)
        $checkRc = $LASTEXITCODE
        try { $StagingData = $checkRaw | ConvertFrom-Json } catch { $StagingData = $null }
        if ($checkRc -ne 0) {
            $StageStatus.stageFfi = "failed"
            if (-not $Json -and -not [string]::IsNullOrWhiteSpace($checkRaw)) {
                [Console]::Error.WriteLine($checkRaw)
            }
            Fail-Pipeline -Code "STAGE_FFI_CHECK_FAILED" -ExitCode 1 -Message "stage-ffi-bundle.mjs --check 校验失败（退出码 $checkRc）"
        }
        $StageStatus.stageFfi = "passed"
    }

    # ---- Stage 3: Web frontend build ----
    if ($RunWeb) {
        Write-Info "== [3/5] Web Vite production build =="
        if ($null -eq (Get-Command "npm" -ErrorAction SilentlyContinue)) {
            $StageStatus.web = "failed"
            Fail-Pipeline -Code "MISSING_NPM" -ExitCode 1 -Message "找不到 npm，无法构建 app/web 前端"
        }
        if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot "app/node_modules"))) {
            $StageStatus.web = "failed"
            Fail-Pipeline -Code "MISSING_NODE_MODULES" -ExitCode 1 -Message "缺少 app/node_modules（请先执行 cd app && npm ci）"
        }
        if ($Json) {
            & npm --prefix app run build 1>&2
        } else {
            & npm --prefix app run build
        }
        if ($LASTEXITCODE -ne 0) {
            $StageStatus.web = "failed"
            Fail-Pipeline -Code "WEB_BUILD_FAILED" -ExitCode 1 -Message "app/web 前端生产构建失败"
        }
        $StageStatus.web = "passed"
    }

    # ---- Stage 4: Cargo build (app/src-tauri) ----
    if ($RunCargo) {
        Write-Info "== [4/5] Cargo build app/src-tauri ($Profile, relocatable /PDBALTPATH) =="
        if ($HostOs -ne "Windows") {
            $StageStatus.cargo = "failed"
            Fail-Pipeline -Code "UNSUPPORTED_HOST_OS" -ExitCode 1 -Message "编译 Windows Tauri 二进制需要在 Windows 主机执行（当前宿主：$HostOs；离线调试请使用 -DryRun、-SkipCargo 或 -VerifyOnly）"
        }
        if ($null -eq (Get-Command "cargo" -ErrorAction SilentlyContinue)) {
            $StageStatus.cargo = "failed"
            Fail-Pipeline -Code "MISSING_CARGO" -ExitCode 1 -Message "找不到 cargo 工具链"
        }
        if (-not (Test-Path -LiteralPath $OutDir)) {
            $StageStatus.cargo = "failed"
            Fail-Pipeline -Code "MISSING_FFI_STAGE_DIR" -ExitCode 1 -Message "缺少已暂存的 FFI 目录：$OutDir"
        }
        $absOutDir = (Resolve-Path -LiteralPath $OutDir).Path
        $prevFfiDir = $env:DSCORE_FFI_DIR
        $prevRustFlags = $env:RUSTFLAGS
        try {
            $env:DSCORE_FFI_DIR = $absOutDir
            $pdbFlag = "-Clink-arg=/PDBALTPATH:%_PDB%"
            if ([string]::IsNullOrWhiteSpace($prevRustFlags)) {
                $env:RUSTFLAGS = $pdbFlag
            } elseif ($prevRustFlags -notmatch [regex]::Escape("/PDBALTPATH:")) {
                $env:RUSTFLAGS = "$prevRustFlags $pdbFlag"
            }
            $cargoArgs = if ($Profile -eq "release") {
                @("build", "--manifest-path", "app/src-tauri/Cargo.toml", "--release", "--features", "tauri/custom-protocol")
            } else {
                @("build", "--manifest-path", "app/src-tauri/Cargo.toml", "--features", "tauri/custom-protocol")
            }
            if ($Json) {
                & cargo @cargoArgs 1>&2
            } else {
                & cargo @cargoArgs
            }
            if ($LASTEXITCODE -ne 0) {
                $StageStatus.cargo = "failed"
                Fail-Pipeline -Code "CARGO_BUILD_FAILED" -ExitCode 1 -Message "app/src-tauri cargo build 失败"
            }
        } finally {
            $env:DSCORE_FFI_DIR = $prevFfiDir
            $env:RUSTFLAGS = $prevRustFlags
        }
        $cargoTargetRoot = if (-not [string]::IsNullOrWhiteSpace($env:CARGO_TARGET_DIR)) {
            $env:CARGO_TARGET_DIR
        } else {
            Join-Path $RepoRoot "app/src-tauri/target"
        }
        $builtExe = Join-Path (Join-Path $cargoTargetRoot $Profile) "matchsticks-driver-station.exe"
        if (-not (Test-Path -LiteralPath $builtExe)) {
            $StageStatus.cargo = "failed"
            Fail-Pipeline -Code "CARGO_BINARY_MISSING" -ExitCode 1 -Message "找不到刚构建的 Windows Tauri 可执行文件：$builtExe"
        }
        $tmpExe = "$TargetBinary.stage-$PID.tmp"
        Copy-Item -LiteralPath $builtExe -Destination $tmpExe -Force
        Move-Item -LiteralPath $tmpExe -Destination $TargetBinary -Force
        $StageStatus.cargo = "passed"
    }

    # ---- Stage 5: Verify Windows bundle (SHA-256 + PE32/PE32+ imports + RSDS PDB leak check) ----
    Write-Info "== [5/5] Verify Windows bundle (SHA-256 + PE32/PE32+ import & RSDS audit) =="
    $verifyRaw = (& node "app/scripts/verify-windows-bundle.mjs" "--binary" $TargetBinary "--bundle-dir" $OutDir "--json" | Out-String)
    $verifyRc = $LASTEXITCODE
    try { $VerifyData = $verifyRaw | ConvertFrom-Json } catch { $VerifyData = $null }
    if ($verifyRc -ne 0) {
        $StageStatus.verify = "failed"
        if ($Json) {
            Emit-ReportJson -Ok $false -ExitCode $verifyRc
        } else {
            [Console]::Error.WriteLine("build-tauri-windows.ps1: Windows 打包 PE 审计失败（退出码 $verifyRc）：")
            if ($null -ne $VerifyData -and $null -ne $VerifyData.errors) {
                foreach ($err in $VerifyData.errors) {
                    [Console]::Error.WriteLine("  - [$($err.code)] $($err.message)")
                }
            } elseif (-not [string]::IsNullOrWhiteSpace($verifyRaw)) {
                [Console]::Error.WriteLine($verifyRaw)
            }
        }
        exit $verifyRc
    }

    $StageStatus.verify = "passed"
    if ($Json) {
        Emit-ReportJson -Ok $true -ExitCode 0
    } else {
        Write-Info "== build-tauri-windows.ps1 通过（mode=$Mode profile=$Profile out-dir=$OutDir）=="
    }
    exit 0
} finally {
    Pop-Location
    if (Test-Path -LiteralPath $WorkTmp) {
        Remove-Item -LiteralPath $WorkTmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}
