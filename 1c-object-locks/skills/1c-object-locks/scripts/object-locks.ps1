<#
.SYNOPSIS
Объектные блокировки 1С («Объект БД(<база>)» в консоли кластера): кто их держит и какой это объект.

.DESCRIPTION
Данные о блокировках берутся через COM-администрирование (object-locks.wsf, нужен зарегистрированный
V83/V85.COMConnector той же версии, что сервер) или через RAS (rac, версия не важна, но RAS должен быть запущен).
Объект по УИД ищется через внешнее соединение, если задан -User (пользователь ИБ; для базы без пользователей — -User '').

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File object-locks.ps1 -Server 192.168.1.10 -InfoBase trade -User Администратор -Password 123
#>
param(
    [string]$Server = 'localhost',          # имя или IP сервера 1С, можно с портом агента: srv:1540
    [Parameter(Mandatory = $true)][string]$InfoBase,
    [string]$ClusterUser = '',
    [string]$ClusterPassword = '',
    [string]$User,                          # пользователь ИБ для поиска объектов; не задан — только УИД
    [string]$Password = '',
    [ValidateSet('auto', 'com', 'rac')][string]$Via = 'auto',
    [int]$RasPort = 1545,
    [string]$Srvr = '',                     # сервер:порт кластера для внешнего соединения, если не <Server>:<порт кластера>
    [string]$ProgId = ''                    # V83.COMConnector или V85.COMConnector; по умолчанию пробуются оба
)
$ErrorActionPreference = 'Stop'
$engine = Join-Path $PSScriptRoot 'object-locks.wsf'
$resolve = $PSBoundParameters.ContainsKey('User')
$ZERO = '00000000-0000-0000-0000-000000000000'
$APPS = @{ '1CV8' = 'толстый клиент'; '1CV8C' = 'тонкий клиент'; 'WebClient' = 'веб-клиент'; 'Designer' = 'конфигуратор';
    'COMConnection' = 'внешнее соединение'; 'BackgroundJob' = 'фоновое задание'; 'WSConnection' = 'веб-сервис';
    'HTTPServiceConnection' = 'HTTP-сервис'; 'SrvrConsole' = 'консоль кластера'; 'MobileClient' = 'мобильный клиент' }

$agentHost = $Server; $agentPort = 1540
if ($Server -match '^(.+):(\d+)$') { $agentHost = $Matches[1]; $agentPort = [int]$Matches[2] }

function Test-Port([string]$h, [int]$p, [int]$ms = 3000) {
    $t = New-Object Net.Sockets.TcpClient
    try {
        $r = $t.BeginConnect($h, $p, $null, $null)
        if (-not $r.AsyncWaitHandle.WaitOne($ms)) { return $false }
        $t.EndConnect($r); return $true
    } catch { return $false } finally { $t.Close() }
}

function Get-Connector([string]$id) {
    $clsid = (Get-ItemProperty "Registry::HKEY_CLASSES_ROOT\$id\CLSID" -ErrorAction SilentlyContinue).'(default)'
    if (-not $clsid) { return $null }
    $dll = (Get-ItemProperty "Registry::HKEY_CLASSES_ROOT\CLSID\$clsid\InprocServer32" -ErrorAction SilentlyContinue).'(default)'
    $ver = ''
    if ($dll) { $ver = Split-Path (Split-Path (Split-Path $dll -Parent) -Parent) -Leaf }
    [pscustomobject]@{ ProgId = $id; Dll = $dll; Version = $ver }
}

function Format-Time([string]$s) {
    $d = [datetime]::MinValue
    if ($s -and [datetime]::TryParseExact($s, 'yyyy-MM-ddTHH:mm:ss', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$d)) {
        return $d.ToString('dd.MM.yyyy HH:mm:ss')
    }
    return $s
}

function Get-SqlRef([string]$u) {
    $p = $u.Split('-')
    '0x' + ($p[3] + $p[4] + $p[2] + $p[1] + $p[0]).ToUpper()
}

# Запуск COM-движка; параметры и пароли идут через переменные окружения, не через командную строку.
function Invoke-Engine([hashtable]$opts) {
    $out = [IO.Path]::GetTempFileName()
    $opts['out'] = $out
    foreach ($k in $opts.Keys) { [Environment]::SetEnvironmentVariable('V8OL_' + $k.ToUpper(), [string]$opts[$k], 'Process') }
    try {
        $p = Start-Process -FilePath "$env:WINDIR\System32\cscript.exe" -ArgumentList '//nologo', '//T:300', "`"$engine`"" -NoNewWindow -Wait -PassThru
        $lines = @()
        if ((Get-Item $out).Length -gt 0) { $lines = @(Get-Content -LiteralPath $out -Encoding Unicode) }
        [pscustomobject]@{ Code = $p.ExitCode; Records = @($lines | Where-Object { $_ } | ForEach-Object { , ($_ -split "`t") }) }
    } finally {
        foreach ($k in $opts.Keys) { [Environment]::SetEnvironmentVariable('V8OL_' + $k.ToUpper(), $null, 'Process') }
        Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue
    }
}

function Quote-Arg([string]$a) {
    if ($a -notmatch '[\s"]') { return $a }
    '"' + ($a -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

$script:rac = $null
function Invoke-RacText([string[]]$racArgs) {
    if (-not $script:rac) {
        $script:rac = Get-ChildItem 'C:\Program Files\1cv8\*\bin\rac.exe', 'C:\Program Files (x86)\1cv8\*\bin\rac.exe' -ErrorAction SilentlyContinue |
            Sort-Object { try { [version](Split-Path (Split-Path $_.DirectoryName -Parent) -Leaf) } catch { [version]'0.0' } } -Descending |
            Select-Object -First 1 -ExpandProperty FullName
        if (-not $script:rac) { throw 'rac.exe не найден: нужна установленная платформа 1С с компонентом сервера' }
    }
    $psi = New-Object Diagnostics.ProcessStartInfo $script:rac
    $psi.Arguments = (@("${agentHost}:$RasPort") + $racArgs | ForEach-Object { Quote-Arg $_ }) -join ' '
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $errBuf = New-Object IO.MemoryStream
    $errCopy = $p.StandardError.BaseStream.CopyToAsync($errBuf)
    $outBuf = New-Object IO.MemoryStream
    $p.StandardOutput.BaseStream.CopyTo($outBuf)
    $p.WaitForExit(); $errCopy.Wait()
    if ($p.ExitCode -ne 0) {
        throw ('rac ' + ($racArgs -join ' ' -replace '--cluster-pwd=\S+', '--cluster-pwd=***') + ': ' + (ConvertFrom-RacBytes $errBuf.ToArray()).Trim())
    }
    ConvertFrom-RacBytes $outBuf.ToArray()
}

# rac пишет в кодировке консоли: с консолью UTF-8 — UTF-8, без консоли (как здесь) — OEM (cp866).
function ConvertFrom-RacBytes([byte[]]$b) {
    try { (New-Object Text.UTF8Encoding($false, $true)).GetString($b) }
    catch { [Text.Encoding]::GetEncoding([Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage).GetString($b) }
}

# Ответ rac — блоки «ключ : значение», разделённые пустой строкой; строковые значения в кавычках.
function Invoke-Rac([string[]]$racArgs) {
    $text = Invoke-RacText $racArgs
    $blocks = @(); $cur = $null
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^\s*$') { if ($cur) { $blocks += $cur; $cur = $null }; continue }
        if ($line -match '^([\w-]+)\s*:\s?(.*)$') {
            if (-not $cur) { $cur = @{} }
            $v = $Matches[2].Trim()
            if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) { $v = $v.Substring(1, $v.Length - 2).Replace('""', '"') }
            $cur[$Matches[1]] = $v
        }
    }
    if ($cur) { $blocks += $cur }
    , $blocks
}

function Get-ViaRac {
    $auth = @()
    if ($ClusterUser) { $auth = @("--cluster-user=$ClusterUser", "--cluster-pwd=$ClusterPassword") }
    $names = @()
    foreach ($c in (Invoke-Rac @('cluster', 'list'))) {
        $ibs = Invoke-Rac (@('infobase', 'summary', 'list', "--cluster=$($c['cluster'])") + $auth)
        $names += $ibs | ForEach-Object { $_['name'] }
        $ib = $ibs | Where-Object { $_['name'] -eq $InfoBase } | Select-Object -First 1
        if (-not $ib) { continue }
        $sel = (@("--cluster=$($c['cluster'])", "--infobase=$($ib['infobase'])") + $auth)
        $sessions = @{}
        foreach ($s in (Invoke-Rac (@('session', 'list') + $sel))) { $sessions[$s['session']] = $s }
        $recs = @(, @('CLUSTER', $c['host'], $c['port'], $ib['name'], 'rac ' + (Split-Path (Split-Path (Split-Path $script:rac -Parent) -Parent) -Leaf)))
        foreach ($l in (Invoke-Rac (@('lock', 'list') + $sel))) {
            $obj = $l['object'].ToLower()
            if ($l['descr'] -notmatch '^(Объект|Об.єкт|Object|DB object)' -and $obj -eq $ZERO) { continue }
            $s = $sessions[$l['session']]
            if ($s) { $recs += , @('LOCK', $obj, $l['locked'], $l['descr'], $s['session-id'], $s['user-name'], $s['host'], $s['app-id'], $s['started-at'], $s['last-active-at']) }
            else { $recs += , @('LOCK', $obj, $l['locked'], $l['descr'], '', '', '', '', '', '') }
        }
        return [pscustomobject]@{ Code = 0; Records = $recs; ClusterPort = $c['port'] }
    }
    [pscustomobject]@{ Code = 5; Records = @(, @('ERROR', 'NO_IB', ($names -join ', '))); ClusterPort = '' }
}

function Write-Report($records, [string]$source) {
    $cl = $records | Where-Object { $_[0] -eq 'CLUSTER' } | Select-Object -First 1
    $locks = @($records | Where-Object { $_[0] -eq 'LOCK' })
    $found = @{}
    foreach ($r in ($records | Where-Object { $_[0] -eq 'RESOLVED' })) { $found[$r[1]] = "$($r[2]): $($r[3])" }
    $notes = @($records | Where-Object { $_[0] -eq 'NOTE' } | ForEach-Object { $_[1] })
    if (-not $locks.Count) {
        "Объектных блокировок в базе $($cl[3]) нет (кластер $($cl[1]):$($cl[2]), данные: $source)."
        return
    }
    "База $($cl[3]), кластер $($cl[1]):$($cl[2]), объектных блокировок: $($locks.Count) (данные: $source)"
    $sorted = $locks | Sort-Object @{ Expression = { if ($_[4] -match '^\d+$') { [int]$_[4] } else { [int]::MaxValue } } }, @{ Expression = { $_[2] } }
    foreach ($l in $sorted) {
        ''
        if ($l[4]) {
            $app = $APPS[$l[7]]; if (-not $app) { $app = $l[7] }
            "Сеанс $($l[4]) | $($l[5]) | $($l[6]) | $app | сеанс с $(Format-Time $l[8]), последняя активность $(Format-Time $l[9])"
        } else { 'Сеанс не указан' }
        "  блокировка с $(Format-Time $l[2])  [$($l[3])]"
        if ($l[1] -eq $ZERO) {
            '  объект не ссылочный (запись регистра, константа и т. п.): консоль не сообщает, какой именно'
            continue
        }
        if ($found.ContainsKey($l[1])) { "  $($found[$l[1]])" }
        elseif ($resolve -and -not ($notes | Where-Object { $_ -like 'Внешнее соединение*' })) { '  объект с этим УИД не найден (удалён после блокировки?)' }
        "  УИД $($l[1]), в SQL: _IDRRef = $(Get-SqlRef $l[1])"
    }
    foreach ($n in $notes) { ''; $n }
    if (-not $resolve) { ''; 'Чтобы увидеть сами объекты, добавьте -User и -Password (пользователь ИБ).' }
}

# --- выбор пути
$agentOpen = $false; $rasOpen = $false
if ($Via -ne 'rac') { $agentOpen = Test-Port $agentHost $agentPort }
if ($Via -eq 'rac' -or ($Via -eq 'auto' -and -not $agentOpen)) { $rasOpen = Test-Port $agentHost $RasPort }
$problems = @()

if ($Via -ne 'rac' -and $agentOpen) {
    $ids = if ($ProgId) { @($ProgId) } else { @('V83.COMConnector', 'V85.COMConnector') }
    $connectors = @($ids | ForEach-Object { Get-Connector $_ } | Where-Object { $_ })
    if (-not $connectors.Count) { $problems += "COM: не зарегистрирован ни один из $($ids -join ', ')" }
    foreach ($cn in $connectors) {
        $opts = @{ mode = 'list'; agent = "${agentHost}:$agentPort"; ib = $InfoBase; cuser = $ClusterUser; cpwd = $ClusterPassword; progid = $cn.ProgId }
        if ($resolve) { $opts['resolve'] = '1'; $opts['usr'] = $User; $opts['pwd'] = $Password }
        if ($Srvr) { $opts['srvr'] = $Srvr }
        $r = Invoke-Engine $opts
        $err = $r.Records | Where-Object { $_[0] -eq 'ERROR' } | Select-Object -First 1
        if ($r.Code -eq 0) { Write-Report $r.Records "COM, $($cn.ProgId) $($cn.Version)"; exit 0 }
        if ($r.Code -eq 5) {
            "База $InfoBase на сервере $agentHost не найдена. В кластере есть: $($err[2])"
            $r.Records | Where-Object { $_[0] -eq 'NOTE' } | ForEach-Object { $_[1] }
            exit 1
        }
        $msg = if ($err) { $err[2] } else { "cscript завершился с кодом $($r.Code)" }
        $problems += "COM ($($cn.ProgId) $($cn.Version)): $msg"
        if ($err -and $err[1] -eq 'CLUSTER_AUTH') { break }
    }
    if ($Via -eq 'auto') { $rasOpen = Test-Port $agentHost $RasPort }
} elseif ($Via -ne 'rac') {
    $problems += "агент ${agentHost}:$agentPort не отвечает"
}

if ($Via -ne 'com') {
    if (-not $rasOpen) { $problems += "RAS ${agentHost}:$RasPort не отвечает (служба ras не запущена или порт закрыт)" }
    else {
        try {
            $serverVersion = ''
            try { $serverVersion = (Invoke-RacText @('agent', 'version')).Trim() } catch {}
            $r = Get-ViaRac
            if ($r.Code -eq 5) { "База $InfoBase на сервере $agentHost не найдена. В кластере есть: $($r.Records[0][2])"; exit 1 }
            $recs = @($r.Records)
            $uuids = @($recs | Where-Object { $_[0] -eq 'LOCK' -and $_[1] -ne $ZERO } | ForEach-Object { $_[1] } | Select-Object -Unique)
            if ($resolve -and $uuids.Count) {
                $want = if ($ProgId) { $ProgId } elseif ($serverVersion -like '8.5*') { 'V85.COMConnector' } else { 'V83.COMConnector' }
                $cn = Get-Connector $want
                if (-not $cn) { $recs += , @('NOTE', "Объекты не определены: $want не зарегистрирован") }
                elseif ($serverVersion -and $cn.Version -and $cn.Version -ne $serverVersion) {
                    $recs += , @('NOTE', "Объекты не определены: сервер $serverVersion, а COM-коннектор $($cn.Version); внешнему соединению нужна та же версия")
                }
                else {
                    $target = if ($Srvr) { $Srvr } else { "${agentHost}:$($r.ClusterPort)" }
                    $e = Invoke-Engine @{ mode = 'resolve'; ib = $InfoBase; uuids = ($uuids -join ','); srvr = $target; usr = $User; pwd = $Password; progid = $cn.ProgId }
                    $recs += @($e.Records | Where-Object { $_[0] -in 'RESOLVED', 'NOTE' })
                    $err = $e.Records | Where-Object { $_[0] -eq 'ERROR' } | Select-Object -First 1
                    if ($err) { $recs += , @('NOTE', "Объекты не определены: $($err[2])") }
                }
            }
            foreach ($pr in $problems) { $recs += , @('NOTE', "Через COM не вышло ($pr), данные взяты через RAS.") }
            Write-Report $recs $(if ($serverVersion) { "RAS, сервер $serverVersion" } else { 'RAS' })
            exit 0
        } catch { $problems += "RAS: $($_.Exception.Message)" }
    }
}

# --- ничего не вышло: объяснить почему
"Не удалось получить блокировки базы $InfoBase на сервере ${agentHost}:"
$problems | ForEach-Object { "  - $_" }
if ((($Via -eq 'rac') -or -not $agentOpen) -and (($Via -eq 'com') -or -not $rasOpen)) {
    # Ни один порт 1С не ответил: отличить «нет сети» от «закрыто брандмауэром».
    $ping = $false
    try { $ping = Test-Connection -ComputerName $agentHost -Count 1 -Quiet -ErrorAction Stop } catch {}
    $rdp = Test-Port $agentHost 3389 2000
    if ($ping -or $rdp) {
        'Сервер в сети (' + $(if ($ping) { 'отвечает на ping' } else { 'открыт RDP' }) + '), но порты 1С закрыты: брандмауэр или нестандартные порты.'
        'Отсюда нужны TCP 1540, 1541 и 1560-1591 (для объектов) или RAS на 1545 (только список).'
        if ($rdp) { 'Открыт RDP (3389): можно запустить сценарий на самом сервере (SKILL.md, раздел «Запуск на сервере клиента»).' }
    } else {
        'Сервер не отвечает и на ping: проверьте VPN и маршрут.'
    }
}
$local = @('V83.COMConnector', 'V85.COMConnector' | ForEach-Object { Get-Connector $_ } | Where-Object { $_ } | ForEach-Object { "$($_.ProgId) $($_.Version)" })
'Зарегистрированные COM-коннекторы: ' + $(if ($local.Count) { $local -join ', ' } else { 'нет' })
if ($agentHost -in @('localhost', '127.0.0.1', '::1', '.', $env:COMPUTERNAME)) {
    # Запуск на самом сервере: подсказать коннектор той версии, что у работающего агента.
    foreach ($svc in @(Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object { $_.PathName -match 'ragent\.exe' })) {
        if ($svc.PathName -notmatch '"?([^"]*\\bin)\\ragent\.exe') { continue }
        $bin = $Matches[1]
        $ver = Split-Path (Split-Path $bin -Parent) -Leaf
        "Агент 1С на этой машине: $ver (служба «$($svc.DisplayName)», $($svc.State))."
        $dll = Join-Path $bin 'comcntr.dll'
        if (-not ($local | Where-Object { $_ -like "* $ver" }) -and (Test-Path -LiteralPath $dll)) {
            'Для COM зарегистрируйте коннектор этой версии (командная строка от имени администратора):'
            "  regsvr32 `"$dll`""
        }
    }
}
if ($rasOpen -or (Test-Port $agentHost $RasPort 2000)) {
    try { 'Версия сервера (по RAS): ' + (Invoke-RacText @('agent', 'version')).Trim() } catch {}
}
exit 1
