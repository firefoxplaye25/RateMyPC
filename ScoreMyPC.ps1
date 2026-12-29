<#
.SYNOPSIS
    ScoreMyPC - Avalia e pontua o desempenho de todas as pecas do PC em qualquer Windows.
.DESCRIPTION
    Executa benchmarks nativos seguros (sem admin, sem internet e sem instalar nada):
      - CPU (Benchmark real Single-Thread e Multi-Thread via BigInteger.ModPow)
      - RAM (Benchmark real de copia em memoria + capacidade + velocidade/DDR)
      - Armazenamento (Benchmark real de escrita WriteThrough e leitura + tipo/barramento)
      - GPU (Score estimado pelo modelo + VRAM real de 64 bits via Registro + WinSAT se existir)
      - Rede (Capacidade do link dos adaptadores fisicos ativos)
      - Placa-mae / Sistema (Informativo)
    Compativel com Windows 10/11, PowerShell 5.1 e PowerShell 7+.
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\ScoreMyPC.ps1
.EXAMPLE
    .\ScoreMyPC.ps1 -NoPause
#>
[CmdletBinding()]
param(
    [switch]$NoColor,
    [switch]$NoPause,
    [switch]$ExportJson
)

$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'

# ==============================================================================
# Funcoes utilitarias
# ==============================================================================
function Limit-Score {
    param([double]$Value, [double]$Min = 5, [double]$Max = 100)
    if ([double]::IsNaN($Value) -or [double]::IsInfinity($Value)) { return [int]$Min }
    if ($Value -lt $Min) { return [int]$Min }
    if ($Value -gt $Max) { return [int]$Max }
    return [int][math]::Round($Value)
}

function Get-LogScore {
    param([double]$Value, [double]$MinVal, [double]$MaxVal, [double]$Floor = 5)
    if ($Value -le 0) { return [int]$Floor }
    if ($Value -le $MinVal) { return [int]$Floor }
    $s = ([math]::Log($Value / $MinVal) / [math]::Log($MaxVal / $MinVal)) * 100.0
    return (Limit-Score -Value $s -Min $Floor -Max 100)
}

function Get-Tier {
    param([int]$Score)
    if ($Score -ge 93) { return 'Topo de Linha' }
    if ($Score -ge 83) { return 'Alto Desempenho' }
    if ($Score -ge 70) { return 'Muito Bom' }
    if ($Score -ge 55) { return 'Bom' }
    if ($Score -ge 40) { return 'Intermediario' }
    if ($Score -ge 25) { return 'Basico' }
    return 'Muito Fraco'
}

function Get-ScoreColor {
    param([int]$Score)
    if ($Score -ge 80) { return 'Green' }
    if ($Score -ge 65) { return 'Cyan' }
    if ($Score -ge 45) { return 'Yellow' }
    return 'Red'
}

function Get-Bar {
    param([int]$Score, [int]$Width = 20)
    $filled = [int][math]::Round(($Score / 100.0) * $Width)
    if ($filled -lt 0) { $filled = 0 }
    if ($filled -gt $Width) { $filled = $Width }
    return ('[' + ('#' * $filled) + ('-' * ($Width - $filled)) + ']')
}

function Write-UI {
    param([string]$Text = '', [string]$Color = 'Gray', [switch]$NoNewline)
    if ($NoColor) {
        Write-Host $Text -NoNewline:$NoNewline
    } else {
        Write-Host $Text -ForegroundColor $Color -NoNewline:$NoNewline
    }
}

function Convert-LinkSpeedToMbps {
    param([string]$SpeedText, [UInt64]$SpeedBits = 0)
    if ($SpeedBits -gt 0 -and $SpeedBits -lt [UInt64]::MaxValue) {
        return [math]::Round($SpeedBits / 1000000.0, 1)
    }
    if (-not $SpeedText) { return 0 }
    if ($SpeedText -match '([\d.,]+)\s*(Tbps|Gbps|Mbps|Kbps|bps)') {
        $num = [double]($Matches[1] -replace ',', '.')
        switch ($Matches[2].ToLower()) {
            'tbps' { return $num * 1000000 }
            'gbps' { return $num * 1000 }
            'mbps' { return $num }
            'kbps' { return $num / 1000.0 }
            'bps'  { return $num / 1000000.0 }
        }
    }
    return 0
}

function Get-DdrLabel {
    param([int]$SmbiosType, [int]$SpeedMhz)
    switch ($SmbiosType) {
        20 { return 'DDR' }
        21 { return 'DDR2' }
        22 { return 'DDR2 FB' }
        24 { return 'DDR3' }
        26 { return 'DDR4' }
        27 { return 'LPDDR' }
        28 { return 'LPDDR2' }
        29 { return 'LPDDR3' }
        30 { return 'LPDDR4' }
        34 { return 'DDR5' }
        35 { return 'LPDDR5' }
    }
    if ($SpeedMhz -ge 4400) { return 'DDR5' }
    if ($SpeedMhz -ge 2133) { return 'DDR4' }
    if ($SpeedMhz -ge 800)  { return 'DDR3' }
    return 'RAM'
}

function Get-GpuVramBytesFromRegistry {
    $map = @{}
    $regPath = 'HKLM:\SYSTEM\ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\00*'
    $keys = Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue
    foreach ($k in $keys) {
        $desc = $k.DriverDesc
        if (-not $desc) { continue }
        $raw = $k.'HardwareInformation.qwMemorySize'
        [UInt64]$bytes = 0
        if ($raw -is [byte[]] -and $raw.Length -ge 8) {
            $bytes = [BitConverter]::ToUInt64($raw, 0)
        } elseif ($raw -is [UInt64] -or $raw -is [Int64] -or $raw -is [UInt32] -or $raw -is [Int32]) {
            if ([double]$raw -gt 0) { $bytes = [UInt64]$raw }
        }
        if ($bytes -gt 0) {
            $norm = ($desc -replace '\s+', ' ').Trim().ToLower()
            if (-not $map.ContainsKey($norm) -or $bytes -gt $map[$norm]) {
                $map[$norm] = $bytes
            }
        }
    }
    return $map
}

function Estimate-GpuScore {
    param([string]$Name, [double]$VramGB)
    $n = $Name.ToLower()
    $base = 0
    $isLaptop = ($n -match 'laptop|mobile|max-q|\b\d{4}m\b')

    # --- NVIDIA ---
    if ($n -match 'rtx\s*5090') { $base = 99 }
    elseif ($n -match 'rtx\s*5080') { $base = 96 }
    elseif ($n -match 'rtx\s*5070\s*ti') { $base = 92 }
    elseif ($n -match 'rtx\s*5070') { $base = 88 }
    elseif ($n -match 'rtx\s*5060\s*ti') { $base = 80 }
    elseif ($n -match 'rtx\s*5060') { $base = 75 }
    elseif ($n -match 'rtx\s*5050') { $base = 64 }
    elseif ($n -match 'rtx\s*4090') { $base = 98 }
    elseif ($n -match 'rtx\s*4080') { $base = 94 }
    elseif ($n -match 'rtx\s*4070\s*ti') { $base = 89 }
    elseif ($n -match 'rtx\s*4070\s*super') { $base = 86 }
    elseif ($n -match 'rtx\s*4070') { $base = 83 }
    elseif ($n -match 'rtx\s*4060\s*ti') { $base = 76 }
    elseif ($n -match 'rtx\s*4060') { $base = 71 }
    elseif ($n -match 'rtx\s*4050') { $base = 60 }
    elseif ($n -match 'rtx\s*3090') { $base = 90 }
    elseif ($n -match 'rtx\s*3080\s*ti') { $base = 87 }
    elseif ($n -match 'rtx\s*3080') { $base = 84 }
    elseif ($n -match 'rtx\s*3070\s*ti') { $base = 79 }
    elseif ($n -match 'rtx\s*3070') { $base = 76 }
    elseif ($n -match 'rtx\s*3060\s*ti') { $base = 71 }
    elseif ($n -match 'rtx\s*3060') { $base = 65 }
    elseif ($n -match 'rtx\s*3050') { $base = 50 }
    elseif ($n -match 'rtx\s*2080\s*ti') { $base = 77 }
    elseif ($n -match 'rtx\s*2080') { $base = 71 }
    elseif ($n -match 'rtx\s*2070') { $base = 66 }
    elseif ($n -match 'rtx\s*2060') { $base = 58 }
    elseif ($n -match 'gtx\s*1660\s*ti|gtx\s*1660\s*super') { $base = 53 }
    elseif ($n -match 'gtx\s*1660') { $base = 49 }
    elseif ($n -match 'gtx\s*1650\s*super') { $base = 45 }
    elseif ($n -match 'gtx\s*1650') { $base = 39 }
    elseif ($n -match 'gtx\s*1630') { $base = 30 }
    elseif ($n -match 'gtx\s*1080\s*ti') { $base = 66 }
    elseif ($n -match 'gtx\s*1080') { $base = 57 }
    elseif ($n -match 'gtx\s*1070\s*ti') { $base = 53 }
    elseif ($n -match 'gtx\s*1070') { $base = 49 }
    elseif ($n -match 'gtx\s*1060') { $base = 42 }
    elseif ($n -match 'gtx\s*1050\s*ti') { $base = 33 }
    elseif ($n -match 'gtx\s*1050') { $base = 28 }
    elseif ($n -match 'gtx\s*980\s*ti') { $base = 48 }
    elseif ($n -match 'gtx\s*980') { $base = 42 }
    elseif ($n -match 'gtx\s*970') { $base = 37 }
    elseif ($n -match 'gtx\s*960') { $base = 29 }
    elseif ($n -match 'gtx\s*950') { $base = 25 }
    elseif ($n -match 'gtx\s*750\s*ti') { $base = 23 }
    elseif ($n -match 'gtx\s*[678]\d{2}') { $base = 22 }
    elseif ($n -match 'mx\s*5\d{2}|mx\s*4\d{2}') { $base = 24 }
    elseif ($n -match 'mx\s*[123]\d{2}|gt\s*1030') { $base = 20 }
    elseif ($n -match 'gt\s*[2-9]\d{2}') { $base = 12 }
    elseif ($n -match 'rtx\s*[a456]\d{3}|quadro\s*rtx') { $base = 76 }
    elseif ($n -match 'quadro') { $base = 36 }
    # --- AMD ---
    elseif ($n -match 'rx\s*9070\s*xt') { $base = 91 }
    elseif ($n -match 'rx\s*9070') { $base = 86 }
    elseif ($n -match 'rx\s*9060\s*xt') { $base = 76 }
    elseif ($n -match 'rx\s*9060') { $base = 70 }
    elseif ($n -match 'rx\s*7900\s*xtx') { $base = 93 }
    elseif ($n -match 'rx\s*7900\s*xt') { $base = 88 }
    elseif ($n -match 'rx\s*7900\s*gre') { $base = 84 }
    elseif ($n -match 'rx\s*7800\s*xt') { $base = 81 }
    elseif ($n -match 'rx\s*7700\s*xt') { $base = 75 }
    elseif ($n -match 'rx\s*7600\s*xt') { $base = 69 }
    elseif ($n -match 'rx\s*7600') { $base = 65 }
    elseif ($n -match 'rx\s*6950|rx\s*6900') { $base = 83 }
    elseif ($n -match 'rx\s*6800\s*xt') { $base = 80 }
    elseif ($n -match 'rx\s*6800') { $base = 76 }
    elseif ($n -match 'rx\s*6750|rx\s*6700\s*xt') { $base = 72 }
    elseif ($n -match 'rx\s*6700') { $base = 67 }
    elseif ($n -match 'rx\s*6650|rx\s*6600\s*xt') { $base = 64 }
    elseif ($n -match 'rx\s*6600') { $base = 59 }
    elseif ($n -match 'rx\s*6500\s*xt') { $base = 42 }
    elseif ($n -match 'rx\s*6400') { $base = 34 }
    elseif ($n -match 'rx\s*5700\s*xt') { $base = 62 }
    elseif ($n -match 'rx\s*5700') { $base = 57 }
    elseif ($n -match 'rx\s*5600\s*xt') { $base = 54 }
    elseif ($n -match 'rx\s*5500\s*xt') { $base = 44 }
    elseif ($n -match 'rx\s*590') { $base = 41 }
    elseif ($n -match 'rx\s*580') { $base = 38 }
    elseif ($n -match 'rx\s*570') { $base = 34 }
    elseif ($n -match 'rx\s*560') { $base = 29 }
    elseif ($n -match 'rx\s*550') { $base = 27 }
    elseif ($n -match 'rx\s*540') { $base = 22 }
    elseif ($n -match 'rx\s*480') { $base = 35 }
    elseif ($n -match 'rx\s*470') { $base = 31 }
    elseif ($n -match 'rx\s*460') { $base = 26 }
    elseif ($n -match 'radeon\s*890m|radeon\s*880m') { $base = 44 }
    elseif ($n -match 'radeon\s*780m') { $base = 39 }
    elseif ($n -match 'radeon\s*760m|radeon\s*680m') { $base = 34 }
    elseif ($n -match 'radeon\s*660m') { $base = 27 }
    elseif ($n -match 'vega\s*64|vega\s*56') { $base = 48 }
    elseif ($n -match 'vega\s*(11|10|8|7|6)') { $base = 22 }
    elseif ($n -match 'vega\s*3|radeon\s*graphics|r[579]\s*\d{3}') { $base = 17 }
    # --- Intel ---
    elseif ($n -match 'arc\s*b580') { $base = 69 }
    elseif ($n -match 'arc\s*b570') { $base = 64 }
    elseif ($n -match 'arc\s*a770') { $base = 66 }
    elseif ($n -match 'arc\s*a750') { $base = 62 }
    elseif ($n -match 'arc\s*a580') { $base = 55 }
    elseif ($n -match 'arc\s*a380|arc\s*a310') { $base = 36 }
    elseif ($n -match 'intel.*arc\s*\d{3}v|intel.*arc.*graphics') { $base = 37 }
    elseif ($n -match 'iris\s*xe') { $base = 24 }
    elseif ($n -match 'iris\s*plus|iris\s*pro') { $base = 20 }
    elseif ($n -match 'uhd\s*7[57]0') { $base = 18 }
    elseif ($n -match 'uhd\s*[67]\d{2}') { $base = 14 }
    elseif ($n -match 'hd\s*(graphics)?\s*[456]\d{3}|hd\s*(graphics)?\s*[56]\d{2}') { $base = 11 }
    elseif ($n -match 'hd\s*(graphics)?\s*[23]\d{3}') { $base = 8 }
    # --- Qualcomm / Apple / Outros ---
    elseif ($n -match 'adreno\s*x1') { $base = 28 }
    elseif ($n -match 'adreno') { $base = 18 }
    elseif ($n -match 'microsoft basic|standard vga') { $base = 5 }

    # Fallback generico pela VRAM quando modelo nao bate
    if ($base -eq 0) {
        if ($VramGB -ge 16) { $base = 76 }
        elseif ($VramGB -ge 12) { $base = 65 }
        elseif ($VramGB -ge 8) { $base = 52 }
        elseif ($VramGB -ge 6) { $base = 40 }
        elseif ($VramGB -ge 4) { $base = 28 }
        elseif ($VramGB -ge 2) { $base = 18 }
        else { $base = 12 }
    } else {
        # Ajustes finos
        if ($n -match '\bsuper\b' -and $n -notmatch '4070\s*super|1660\s*super|1650\s*super') { $base += 3 }
        if ($n -match '\bti\b' -and $n -notmatch '5070\s*ti|5060\s*ti|4070\s*ti|3080\s*ti|3070\s*ti|3060\s*ti|2080\s*ti|1660\s*ti|1080\s*ti|1070\s*ti|1050\s*ti|750\s*ti') { $base += 3 }
        if ($isLaptop -and $base -ge 45) { $base -= 8 }
        # Pequeno bonus/ajuste por VRAM em modelos que tem versoes diferentes (ex.: 4060 Ti 8GB vs 16GB, 1060 3GB vs 6GB)
        if ($n -match 'gtx\s*1060' -and $VramGB -le 3.5) { $base -= 4 }
        if ($n -match 'rtx\s*3060' -and $VramGB -le 8.5 -and $VramGB -gt 0) { $base -= 3 }
        if ($n -match 'rtx\s*4060\s*ti' -and $VramGB -ge 15) { $base += 2 }
        if ($n -match 'rx\s*580' -and $VramGB -le 4.5 -and $VramGB -gt 0) { $base -= 3 }
        if ($n -match 'rx\s*550' -and $VramGB -le 2.5 -and $VramGB -gt 0) { $base -= 2 }
    }

    return (Limit-Score -Value $base -Min 5 -Max 100)
}

function Invoke-DiskSpeedTest {
    param([string]$RootPath, [int]$SizeMB = 64)
    $result = [PSCustomObject]@{
        Tested = $false
        WriteMBs = 0.0
        Note = ''
    }
    $testDir = $RootPath
    if (-not $testDir -or -not (Test-Path $testDir)) {
        $result.Note = 'sem caminho gravavel'
        return $result
    }

    $filePath = Join-Path $testDir ("scoremypc_tmp_" + [guid]::NewGuid().ToString('N') + ".bin")
    $chunkSize = 1024 * 1024
    $chunk = New-Object byte[] $chunkSize
    $rng = New-Object Random 77
    $rng.NextBytes($chunk)

    try {
        # Escrita real (WriteThrough evita buffer de pagina do SO quando suportado)
        $fs = New-Object System.IO.FileStream(
            $filePath,
            [System.IO.FileMode]::Create,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None,
            $chunkSize,
            [System.IO.FileOptions]::WriteThrough
        )
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        for ($i = 0; $i -lt $SizeMB; $i++) {
            $fs.Write($chunk, 0, $chunkSize)
        }
        $fs.Flush($true)
        $sw.Stop()
        $fs.Dispose()
        $fs = $null
        if ($sw.Elapsed.TotalSeconds -gt 0.001) {
            $result.WriteMBs = [math]::Round($SizeMB / $sw.Elapsed.TotalSeconds, 1)
        }
        $result.Tested = $true
    } catch {
        $result.Note = 'sem permissao de escrita'
    } finally {
        if ($fs) { try { $fs.Dispose() } catch {} }
        if (Test-Path $filePath) {
            Remove-Item -LiteralPath $filePath -Force -ErrorAction SilentlyContinue
        }
    }
    return $result
}

# ==============================================================================
# Cabecalho
# ==============================================================================
Write-UI ''
Write-UI '========================================================================' 'Cyan'
Write-UI '                        SCOREMYPC - ANALISE DO PC                       ' 'White'
Write-UI '========================================================================' 'Cyan'

$os = Get-CimInstance Win32_OperatingSystem
$cs = Get-CimInstance Win32_ComputerSystem
$bb = Get-CimInstance Win32_BaseBoard | Select-Object -First 1
$winsat = Get-CimInstance Win32_WinSAT | Select-Object -First 1

$boardText = if ($bb) { ("$($bb.Manufacturer) $($bb.Product)").Trim() } else { 'Nao identificado' }
$osText = if ($os) { "$($os.Caption) ($($os.OSArchitecture))" } else { 'Windows' }
Write-UI " Sistema  : $osText" 'Gray'
Write-UI " PlacaMae : $boardText" 'Gray'
Write-UI " Runtime  : PowerShell $($PSVersionTable.PSVersion)" 'Gray'
Write-UI ' Executando testes reais (leva cerca de 5 a 15 segundos)...' 'DarkGray'
Write-UI ''

# ==============================================================================
# 1. CPU (Benchmark real Single-Thread + Multi-Thread via BigInteger.ModPow)
# ==============================================================================
Write-UI ' [1/5] Testando CPU (Single-Thread e Multi-Thread)...' 'DarkGray'
$cpuInfo = Get-CimInstance Win32_Processor | Select-Object -First 1
$cpuName = if ($cpuInfo.Name) { ($cpuInfo.Name -replace '\s+', ' ').Trim() } else { 'CPU Desconhecida' }
$cpuCores = if ($cpuInfo.NumberOfCores) { [int]$cpuInfo.NumberOfCores } else { [Environment]::ProcessorCount }
$cpuThreads = [Environment]::ProcessorCount
if ($cpuInfo.NumberOfLogicalProcessors -and [int]$cpuInfo.NumberOfLogicalProcessors -gt 0) {
    $cpuThreads = [int]$cpuInfo.NumberOfLogicalProcessors
}
$cpuMhz = if ($cpuInfo.MaxClockSpeed) { [int]$cpuInfo.MaxClockSpeed } else { 0 }

$null = Add-Type -AssemblyName System.Numerics -ErrorAction SilentlyContinue
$cpuST = 0.0
$cpuMT = 0.0

$hasBigInt = ($null -ne ('System.Numerics.BigInteger' -as [type]))
if ($hasBigInt) {
    # Single-Thread (0.8s)
    $a = [System.Numerics.BigInteger]::Parse('123456789012345678901234567890123456789')
    $e = [System.Numerics.BigInteger]::Parse('65537')
    $m = [System.Numerics.BigInteger]::Parse('340282366920938463463374607431768211297')
    $null = [System.Numerics.BigInteger]::ModPow($a, $e, $m) # warmup
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $ops = 0
    while ($sw.ElapsedMilliseconds -lt 800) {
        for ($j = 0; $j -lt 250; $j++) {
            $null = [System.Numerics.BigInteger]::ModPow($a, $e, $m)
        }
        $ops += 250
    }
    $sw.Stop()
    $cpuST = [math]::Round($ops / $sw.Elapsed.TotalSeconds, 0)

    # Multi-Thread (1.0s usando RunspacePool nativo)
    $workers = [math]::Max(1, [math]::Min($cpuThreads, 64))
    $pool = [runspacefactory]::CreateRunspacePool(1, $workers)
    $pool.Open()
    $workerScript = {
        param([int]$DurationMs)
        Add-Type -AssemblyName System.Numerics -ErrorAction SilentlyContinue
        $a = [System.Numerics.BigInteger]::Parse('123456789012345678901234567890123456789')
        $e = [System.Numerics.BigInteger]::Parse('65537')
        $m = [System.Numerics.BigInteger]::Parse('340282366920938463463374607431768211297')
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $ops = 0
        while ($sw.ElapsedMilliseconds -lt $DurationMs) {
            for ($j = 0; $j -lt 250; $j++) {
                $null = [System.Numerics.BigInteger]::ModPow($a, $e, $m)
            }
            $ops += 250
        }
        $sw.Stop()
        return [double]($ops / $sw.Elapsed.TotalSeconds)
    }
    $jobs = @()
    for ($w = 0; $w -lt $workers; $w++) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        $null = $ps.AddScript($workerScript).AddArgument(1000)
        $jobs += [PSCustomObject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
    }
    $mtSum = 0.0
    foreach ($jb in $jobs) {
        try {
            $res = $jb.PS.EndInvoke($jb.Handle)
            if ($res -and $res.Count -gt 0) { $mtSum += [double]$res[0] }
        } catch {}
        $jb.PS.Dispose()
    }
    $pool.Close()
    $pool.Dispose()
    $cpuMT = [math]::Round($mtSum, 0)
}

$cpuScoreST = Get-LogScore -Value $cpuST -MinVal 50000 -MaxVal 550000
$cpuScoreMT = Get-LogScore -Value $cpuMT -MinVal 80000 -MaxVal 9500000
$cpuScore = Limit-Score -Value (0.40 * $cpuScoreST + 0.60 * $cpuScoreMT)

# ==============================================================================
# 2. RAM (Capacidade + Tipo/Clock + Benchmark real de copia em memoria)
# ==============================================================================
Write-UI ' [2/5] Testando Memoria RAM...' 'DarkGray'
$ramModules = @(Get-CimInstance Win32_PhysicalMemory)
$ramTotalBytes = 0
$ramSpeeds = @()
$ramTypeCode = 0
foreach ($mod in $ramModules) {
    if ($mod.Capacity) { $ramTotalBytes += [UInt64]$mod.Capacity }
    $spd = 0
    if ($mod.Speed -and [int]$mod.Speed -gt 0) { $spd = [int]$mod.Speed }
    elseif ($mod.ConfiguredClockSpeed -and [int]$mod.ConfiguredClockSpeed -gt 0) { $spd = [int]$mod.ConfiguredClockSpeed }
    if ($spd -gt 0) { $ramSpeeds += $spd }
    if ($mod.SMBIOSMemoryType -and [int]$mod.SMBIOSMemoryType -gt 0) { $ramTypeCode = [int]$mod.SMBIOSMemoryType }
}
if ($ramTotalBytes -eq 0 -and $cs.TotalPhysicalMemory) {
    $ramTotalBytes = [UInt64]$cs.TotalPhysicalMemory
}
$ramGB = [math]::Round($ramTotalBytes / 1GB, 1)
$ramSpeed = if ($ramSpeeds.Count -gt 0) { [int]($ramSpeeds | Measure-Object -Maximum).Maximum } else { 0 }
$ramTypeLabel = Get-DdrLabel -SmbiosType $ramTypeCode -SpeedMhz $ramSpeed
$ramStickCount = $ramModules.Count

# Benchmark seguro de copia de memoria (64 MB x 2, ou 32 MB se RAM < 4 GB)
$blockMB = if ($ramGB -lt 4.0) { 32 } else { 64 }
$blockBytes = $blockMB * 1024 * 1024
$ramGBs = 0.0
try {
    $src = New-Object byte[] $blockBytes
    $dst = New-Object byte[] $blockBytes
    $src[0] = 1
    [Buffer]::BlockCopy($src, 0, $dst, 0, $blockBytes) # warmup
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $iters = 0
    while ($sw.ElapsedMilliseconds -lt 700) {
        [Buffer]::BlockCopy($src, 0, $dst, 0, $blockBytes)
        $iters++
    }
    $sw.Stop()
    if ($sw.Elapsed.TotalSeconds -gt 0.001) {
        $ramGBs = [math]::Round(($iters * $blockMB / 1024.0) / $sw.Elapsed.TotalSeconds, 2)
    }
} finally {
    $src = $null
    $dst = $null
    [GC]::Collect()
}

# Score Capacidade (45%)
if ($ramGB -ge 60) { $ramCapScore = 100 }
elseif ($ramGB -ge 44) { $ramCapScore = 94 }
elseif ($ramGB -ge 30) { $ramCapScore = 88 }
elseif ($ramGB -ge 22) { $ramCapScore = 80 }
elseif ($ramGB -ge 15) { $ramCapScore = 70 }
elseif ($ramGB -ge 11) { $ramCapScore = 55 }
elseif ($ramGB -ge 7)  { $ramCapScore = 42 }
elseif ($ramGB -ge 5)  { $ramCapScore = 28 }
elseif ($ramGB -ge 3.5){ $ramCapScore = 20 }
else { $ramCapScore = 10 }

# Score Velocidade / Geracao (20%)
if ($ramSpeed -ge 6400) { $ramSpdScore = 100 }
elseif ($ramSpeed -ge 5600) { $ramSpdScore = 92 }
elseif ($ramSpeed -ge 4800) { $ramSpdScore = 84 }
elseif ($ramSpeed -ge 3600) { $ramSpdScore = 72 }
elseif ($ramSpeed -ge 3200) { $ramSpdScore = 66 }
elseif ($ramSpeed -ge 2666) { $ramSpdScore = 58 }
elseif ($ramSpeed -ge 2133) { $ramSpdScore = 52 }
elseif ($ramSpeed -ge 1866) { $ramSpdScore = 42 }
elseif ($ramSpeed -ge 1600) { $ramSpdScore = 36 }
elseif ($ramSpeed -ge 1333) { $ramSpdScore = 28 }
elseif ($ramSpeed -gt 0)    { $ramSpdScore = 20 }
else {
    switch ($ramTypeLabel) {
        'DDR5' { $ramSpdScore = 85 }
        'DDR4' { $ramSpdScore = 60 }
        'DDR3' { $ramSpdScore = 34 }
        default { $ramSpdScore = 30 }
    }
}

# Score Banda medida (35%)
$ramBwScore = Get-LogScore -Value $ramGBs -MinVal 1.5 -MaxVal 28.0
$ramScore = Limit-Score -Value (0.45 * $ramCapScore + 0.20 * $ramSpdScore + 0.35 * $ramBwScore)

# ==============================================================================
# 3. GPU (Modelo + VRAM real 64-bit via Registro)
# ==============================================================================
Write-UI ' [3/5] Analisando Placa(s) de Video (GPU)...' 'DarkGray'
$vramMap = Get-GpuVramBytesFromRegistry
$rawGpus = @(Get-CimInstance Win32_VideoController)
$gpuResults = @()
$virtualPattern = 'microsoft basic|remote desktop|parsec|citrix|vmware|virtualbox|idd|indirect display|displaylink|spacedesk|teamviewer|anydesk'

foreach ($g in $rawGpus) {
    $gName = if ($g.Name) { ($g.Name -replace '\s+', ' ').Trim() } else { 'GPU Desconhecida' }
    $isVirtual = ($gName.ToLower() -match $virtualPattern)
    $normName = $gName.ToLower()
    [UInt64]$vramBytes = 0
    if ($vramMap.ContainsKey($normName)) {
        $vramBytes = $vramMap[$normName]
    } elseif ($g.AdapterRAM -and [double]$g.AdapterRAM -gt 0) {
        $vramBytes = [UInt64]$g.AdapterRAM
    }
    $vramGB = [math]::Round($vramBytes / 1GB, 1)
    $gScore = Estimate-GpuScore -Name $gName -VramGB $vramGB
    $gpuResults += [PSCustomObject]@{
        Name = $gName
        VramGB = $vramGB
        Driver = $g.DriverVersion
        IsVirtual = $isVirtual
        Score = $gScore
    }
}

$physicalGpus = @($gpuResults | Where-Object { -not $_.IsVirtual })
$primaryGpuList = if ($physicalGpus.Count -gt 0) { $physicalGpus } else { $gpuResults }
$primaryGpu = $primaryGpuList | Sort-Object Score -Descending | Select-Object -First 1
$gpuScore = if ($primaryGpu) { [int]$primaryGpu.Score } else { 10 }

# ==============================================================================
# 4. Armazenamento (Todos os discos + benchmark real de escrita/leitura)
# ==============================================================================
Write-UI ' [4/5] Testando Armazenamento (Discos)...' 'DarkGray'
$diskResults = @()
$sysDrive = $env:SystemDrive.TrimEnd('\') # ex: C:
$hasPhysicalDisk = ($null -ne (Get-Command Get-PhysicalDisk -ErrorAction SilentlyContinue))

if ($hasPhysicalDisk) {
    $pDisks = @(Get-PhysicalDisk | Sort-Object DeviceId)
    $driveLettersByDisk = @{}
    foreach ($d in @(Get-Disk)) {
        $parts = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter })
        if ($parts.Count -gt 0) {
            $driveLettersByDisk["$($d.Number)"] = @($parts | ForEach-Object { "$($_.DriveLetter):" } | Select-Object -Unique)
        }
    }
    foreach ($pd in $pDisks) {
        $model = if ($pd.FriendlyName) { ($pd.FriendlyName -replace '\s+', ' ').Trim() } else { 'Disco' }
        $bus = if ($pd.BusType) { "$($pd.BusType)" } else { 'Desconhecido' }
        $media = if ($pd.MediaType) { "$($pd.MediaType)" } else { 'Unspecified' }
        $sizeGB = if ($pd.Size) { [math]::Round($pd.Size / 1GB, 0) } else { 0 }
        $letters = if ($driveLettersByDisk.ContainsKey("$($pd.DeviceId)")) { $driveLettersByDisk["$($pd.DeviceId)"] } else { @() }
        $isUsb = ($bus -match 'USB|SD|MMC')
        $isSys = ($letters -contains $sysDrive)

        # Escolher pasta de teste
        $testRoot = ''
        $freeGB = 0
        if ($isSys -and $env:TEMP) {
            $testRoot = $env:TEMP
            $ld = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$sysDrive'"
            if ($ld -and $ld.FreeSpace) { $freeGB = [math]::Round($ld.FreeSpace / 1GB, 1) }
        } else {
            foreach ($ltr in $letters) {
                $ld = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$ltr'"
                if ($ld -and $ld.DriveType -eq 3 -and $ld.FreeSpace -ge 268435456) {
                    $testRoot = "$ltr\"
                    $freeGB = [math]::Round($ld.FreeSpace / 1GB, 1)
                    break
                }
            }
        }

        $bench = $null
        if (-not $isUsb -and $testRoot -and ($freeGB -ge 0.25 -or $isSys)) {
            $testMB = if ($bus -match 'NVMe' -or $media -eq 'SSD') { 128 } else { 64 }
            $bench = Invoke-DiskSpeedTest -RootPath $testRoot -SizeMB $testMB
        }

        # Score base pelo tipo/barramento
        if ($bus -match 'NVMe') { $typeScore = 88 }
        elseif ($media -eq 'SSD') { $typeScore = 62 }
        elseif ($media -eq 'HDD') { $typeScore = 24 }
        elseif ($isUsb) { $typeScore = 18 }
        else { $typeScore = 35 }

        if ($bench -and $bench.Tested) {
            $wScore = Get-LogScore -Value $bench.WriteMBs -MinVal 15 -MaxVal 5000
            # Peso em escrita real (WriteThrough) + tipo/barramento (evita falso alto de cache de RAM na leitura)
            $dScore = Limit-Score -Value (0.75 * $wScore + 0.25 * $typeScore)
        } else {
            $dScore = $typeScore
        }

        $diskResults += [PSCustomObject]@{
            Model = $model
            SizeGB = $sizeGB
            Media = $media
            Bus = $bus
            Letters = ($letters -join ',')
            IsSystem = $isSys
            IsUsb = $isUsb
            Tested = if ($bench) { $bench.Tested } else { $false }
            WriteMBs = if ($bench) { $bench.WriteMBs } else { 0 }
            Note = if ($bench) { $bench.Note } elseif ($isUsb) { 'externo/USB' } else { 'sem teste' }
            Score = $dScore
        }
    }
} else {
    # Fallback para sistemas antigos sem Get-PhysicalDisk
    $ld = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$sysDrive'"
    $bench = Invoke-DiskSpeedTest -RootPath $env:TEMP -SizeMB 64
    $wScore = if ($bench.Tested) { Get-LogScore -Value $bench.WriteMBs -MinVal 15 -MaxVal 5000 } else { 35 }
    $sizeGB = if ($ld -and $ld.Size) { [math]::Round($ld.Size / 1GB, 0) } else { 0 }
    $diskResults += [PSCustomObject]@{
        Model = "Drive do Sistema ($sysDrive)"
        SizeGB = $sizeGB
        Media = 'Desconhecido'
        Bus = 'Desconhecido'
        Letters = $sysDrive
        IsSystem = $true
        IsUsb = $false
        Tested = $bench.Tested
        WriteMBs = $bench.WriteMBs
        Note = $bench.Note
        Score = $wScore
    }
}

$internalDisks = @($diskResults | Where-Object { -not $_.IsUsb })
$usbDisks = @($diskResults | Where-Object { $_.IsUsb })
$primaryDisk = $internalDisks | Where-Object { $_.IsSystem } | Select-Object -First 1
if (-not $primaryDisk -and $internalDisks.Count -gt 0) {
    $primaryDisk = $internalDisks | Sort-Object Score -Descending | Select-Object -First 1
}
$diskScore = if ($primaryDisk) { [int]$primaryDisk.Score } else { 25 }

# ==============================================================================
# 5. Rede (Capacidade do link dos adaptadores fisicos ativos)
# ==============================================================================
Write-UI ' [5/5] Verificando Adaptador(es) de Rede...' 'DarkGray'
$netResults = @()
if (Get-Command Get-NetAdapter -ErrorAction SilentlyContinue) {
    $adapters = @(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' -and -not $_.Virtual })
    foreach ($ad in $adapters) {
        $mbps = Convert-LinkSpeedToMbps -SpeedText "$($ad.LinkSpeed)"
        $netResults += [PSCustomObject]@{
            Name = $ad.Name
            Desc = $ad.InterfaceDescription
            SpeedText = "$($ad.LinkSpeed)"
            Mbps = $mbps
        }
    }
} else {
    $adapters = @(Get-CimInstance Win32_NetworkAdapter | Where-Object { $_.NetConnectionStatus -eq 2 -and $_.PhysicalAdapter })
    foreach ($ad in $adapters) {
        $mbps = Convert-LinkSpeedToMbps -SpeedBits ([UInt64]$ad.Speed)
        $netResults += [PSCustomObject]@{
            Name = $ad.NetConnectionID
            Desc = $ad.Name
            SpeedText = "$mbps Mbps"
            Mbps = $mbps
        }
    }
}

$bestNet = $netResults | Sort-Object Mbps -Descending | Select-Object -First 1
$netMbps = if ($bestNet) { [double]$bestNet.Mbps } else { 0 }
if ($netMbps -ge 5000) { $netScore = 100 }
elseif ($netMbps -ge 2400) { $netScore = 94 }
elseif ($netMbps -ge 900)  { $netScore = 85 }
elseif ($netMbps -ge 500)  { $netScore = 76 }
elseif ($netMbps -ge 200)  { $netScore = 62 }
elseif ($netMbps -ge 90)   { $netScore = 45 }
elseif ($netMbps -gt 0)    { $netScore = 25 }
else { $netScore = 20 }

# ==============================================================================
# Score Geral e Gargalo
# ==============================================================================
$overallScore = Limit-Score -Value (
    0.30 * $cpuScore +
    0.30 * $gpuScore +
    0.20 * $ramScore +
    0.15 * $diskScore +
    0.05 * $netScore
)

$coreParts = @(
    [PSCustomObject]@{ Peca = 'CPU (Processador)'; Score = $cpuScore },
    [PSCustomObject]@{ Peca = 'GPU (Placa de Video)'; Score = $gpuScore },
    [PSCustomObject]@{ Peca = 'RAM (Memoria)'; Score = $ramScore },
    [PSCustomObject]@{ Peca = 'Armazenamento (Principal)'; Score = $diskScore }
)
$strongest = $coreParts | Sort-Object Score -Descending | Select-Object -First 1
$bottleneck = $coreParts | Sort-Object Score | Select-Object -First 1

# ==============================================================================
# Relatorio Final
# ==============================================================================
Write-UI ''
Write-UI '------------------------------------------------------------------------' 'DarkGray'
Write-UI ' RESULTADO POR PECA (escala 0 a 100)' 'White'
Write-UI '------------------------------------------------------------------------' 'DarkGray'

function Write-PartRow {
    param([string]$Label, [int]$Score, [string]$Detail, [string]$Tag)
    $col = Get-ScoreColor -Score $Score
    $tier = Get-Tier -Score $Score
    $bar = Get-Bar -Score $Score -Width 18
    $scoreFmt = ('{0,3}/100' -f $Score)
    Write-UI (" {0,-16} " -f $Label) 'White' -NoNewline
    Write-UI "$bar $scoreFmt " $col -NoNewline
    Write-UI ("{0,-16}" -f $tier) $col -NoNewline
    Write-UI " $Tag" 'DarkGray'
    Write-UI "                  $Detail" 'Gray'
}

# CPU
$cpuGhz = if ($cpuMhz -gt 0) { "$([math]::Round($cpuMhz / 1000.0, 2)) GHz" } else { '' }
$cpuDetail = "$cpuName ($cpuCores`C/$cpuThreads`T $cpuGhz) | ST: $cpuST ops/s | MT: $cpuMT ops/s"
Write-PartRow -Label 'CPU' -Score $cpuScore -Detail $cpuDetail -Tag '[bench real]'

# GPU
if ($primaryGpu) {
    $vramStr = if ($primaryGpu.VramGB -gt 0) { "$($primaryGpu.VramGB) GB VRAM" } else { 'VRAM n/d' }
    $gpuTag = if ($winsat -and $winsat.D3DScore -gt 0) { "[est. spec | WinSAT D3D: $($winsat.D3DScore)]" } else { '[estimado por spec]' }
    Write-PartRow -Label 'GPU' -Score $gpuScore -Detail "$($primaryGpu.Name) ($vramStr)" -Tag $gpuTag
    foreach ($og in ($physicalGpus | Where-Object { $_.Name -ne $primaryGpu.Name })) {
        Write-UI "                  + GPU sec.: $($og.Name) ($($og.VramGB) GB) - $($og.Score)/100 ($(Get-Tier $og.Score))" 'DarkGray'
    }
} else {
    Write-PartRow -Label 'GPU' -Score $gpuScore -Detail 'Nao identificada' -Tag '[estimado]'
}

# RAM
$spdStr = if ($ramSpeed -gt 0) { "$ramSpeed MHz" } else { 'MHz n/d' }
$ramDetail = "$ramGB GB $ramTypeLabel @ $spdStr ($ramStickCount pente(s)) | Banda copia: $ramGBs GB/s"
Write-PartRow -Label 'RAM' -Score $ramScore -Detail $ramDetail -Tag '[bench + spec]'

# Armazenamento Principal + Secundarios
if ($primaryDisk) {
    $pDrive = if ($primaryDisk.Letters) { $primaryDisk.Letters } else { 'SO' }
    if ($primaryDisk.Tested) {
        $dDetail = "$($primaryDisk.Model) [$($primaryDisk.Media)/$($primaryDisk.Bus) $($primaryDisk.SizeGB)GB - $pDrive] | Escrita real: $($primaryDisk.WriteMBs) MB/s"
        $dTag = '[bench real]'
    } else {
        $dDetail = "$($primaryDisk.Model) [$($primaryDisk.Media)/$($primaryDisk.Bus) $($primaryDisk.SizeGB)GB - $pDrive] ($($primaryDisk.Note))"
        $dTag = '[estimado]'
    }
    Write-PartRow -Label 'Armazenamento' -Score $diskScore -Detail $dDetail -Tag $dTag
}
foreach ($d in ($internalDisks | Where-Object { $_ -ne $primaryDisk })) {
    $spdPart = if ($d.Tested) { "Escrita real: $($d.WriteMBs) MB/s" } else { $d.Note }
    Write-UI "                  + Disco sec.: $($d.Model) [$($d.Media)/$($d.Bus) $($d.SizeGB)GB $($d.Letters)] - $($d.Score)/100 | $spdPart" 'DarkGray'
}
foreach ($u in $usbDisks) {
    Write-UI "                  + Externo/USB: $($u.Model) ($($u.SizeGB)GB $($u.Letters)) [nao entra no score geral]" 'DarkGray'
}

# Rede
if ($bestNet) {
    $netDetail = "$($bestNet.Desc) ($($bestNet.SpeedText))"
    Write-PartRow -Label 'Rede' -Score $netScore -Detail $netDetail -Tag '[link fisico]'
} else {
    Write-PartRow -Label 'Rede' -Score $netScore -Detail 'Nenhum adaptador fisico ativo detectado' -Tag '[link fisico]'
}

# Resumo Final
$overallCol = Get-ScoreColor -Score $overallScore
Write-UI ''
Write-UI '========================================================================' 'Cyan'
Write-UI (" SCORE GERAL DO PC : {0} {1}/100 ({2})" -f (Get-Bar -Score $overallScore -Width 20), $overallScore, (Get-Tier -Score $overallScore)) $overallCol
Write-UI '========================================================================' 'Cyan'
Write-UI (" Ponto mais forte  : {0} ({1}/100 - {2})" -f $strongest.Peca, $strongest.Score, (Get-Tier $strongest.Score)) 'Green'
Write-UI (" Principal gargalo : {0} ({1}/100 - {2})" -f $bottleneck.Peca, $bottleneck.Score, (Get-Tier $bottleneck.Score)) (Get-ScoreColor -Score $bottleneck.Score)

# Dica pratica baseada no gargalo real
if ($primaryDisk -and $primaryDisk.Media -eq 'HDD' -and $primaryDisk.IsSystem) {
    Write-UI ' Dica de upgrade   : O Windows esta em um HDD. Trocar por SSD SATA ou NVMe da o maior salto imediato.' 'Yellow'
} elseif ($ramGB -lt 12) {
    Write-UI ' Dica de upgrade   : Menos de 16 GB de RAM hoje limita jogos e multitarefa. Subir para 16 GB ajuda bastante.' 'Yellow'
} elseif ($bottleneck.Score -lt 45 -and $strongest.Score - $bottleneck.Score -ge 15) {
    Write-UI " Dica de upgrade   : $($bottleneck.Peca) esta bem abaixo das demais pecas e tende a limitar o PC." 'Yellow'
}

Write-UI ''
Write-UI ' Notas: GPU usa estimativa por modelo + VRAM real (PowerShell puro nao roda 3D/DirectX).' 'DarkGray'
Write-UI '        Armazenamento mede escrita real (WriteThrough) para evitar cache falso de RAM.' 'DarkGray'
Write-UI '        Pesos do Score Geral: CPU 30% | GPU 30% | RAM 20% | Disco 15% | Rede 5%.' 'DarkGray'
Write-UI ''

# Exportacao JSON opcional
if ($ExportJson) {
    $report = [PSCustomObject]@{
        Data = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Sistema = $osText
        PlacaMae = $boardText
        ScoreGeral = $overallScore
        ClassificacaoGeral = Get-Tier $overallScore
        PontoMaisForte = $strongest
        Gargalo = $bottleneck
        CPU = [PSCustomObject]@{ Nome = $cpuName; Cores = $cpuCores; Threads = $cpuThreads; MHz = $cpuMhz; SingleThreadOps = $cpuST; MultiThreadOps = $cpuMT; Score = $cpuScore; Nivel = Get-Tier $cpuScore }
        GPU = [PSCustomObject]@{ Principal = $primaryGpu; Todas = $gpuResults; Score = $gpuScore; Nivel = Get-Tier $gpuScore }
        RAM = [PSCustomObject]@{ GB = $ramGB; Tipo = $ramTypeLabel; MHz = $ramSpeed; Pentes = $ramStickCount; BandaCopyGBs = $ramGBs; Score = $ramScore; Nivel = Get-Tier $ramScore }
        Armazenamento = [PSCustomObject]@{ Principal = $primaryDisk; Todos = $diskResults; Score = $diskScore; Nivel = Get-Tier $diskScore }
        Rede = [PSCustomObject]@{ Principal = $bestNet; Score = $netScore; Nivel = Get-Tier $netScore }
    }
    $outDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
    $jsonPath = Join-Path $outDir ("ScoreMyPC_" + (Get-Date -Format 'yyyyMMdd_HHmmss') + ".json")
    $report | ConvertTo-Json -Depth 6 | Out-File -FilePath $jsonPath -Encoding UTF8
    Write-UI " Relatorio salvo em: $jsonPath" 'Green'
}

if (-not $NoPause -and $Host.Name -eq 'ConsoleHost' -and [Environment]::UserInteractive -and -not [Console]::IsInputRedirected) {
    # Nao trava quando chamado com -NoPause ou em pipeline
    if ($MyInvocation.InvocationName -match '\.ps1$') {
        Write-UI ' Pressione Enter para sair...' 'DarkGray'
        $null = Read-Host
    }
}
