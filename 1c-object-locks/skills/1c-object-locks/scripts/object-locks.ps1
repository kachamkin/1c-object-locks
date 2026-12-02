<#
.SYNOPSIS
Объектные блокировки 1С («Объект БД(<база>)» в консоли кластера): кто их держит и какой это объект.

.DESCRIPTION
Серверная база: данные о блокировках берутся через COM-администрирование (object-locks.wsf, нужен
зарегистрированный V83/V85.COMConnector той же версии, что сервер) или через RAS (rac, версия не важна, но RAS
должен быть запущен).
Файловая база (-Path): блокировки читаются из служебной базы 1Cv8tmp.1CD в каталоге базы (tmpdb.cs), без 1С.
Объект по УИД ищется через внешнее соединение, если задан -User (пользователь ИБ; для базы без пользователей — -User '').

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File object-locks.ps1 -Server 192.168.1.10 -InfoBase trade -User Администратор -Password 123

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File object-locks.ps1 -Path \\fs01\Bases\Trade -User Администратор
#>
param(
    [string]$Server = 'localhost',          # имя или IP сервера 1С, можно с портом агента: srv:1540
    [string]$InfoBase = '',                 # имя ИБ в кластере (серверная база)
    [string]$Path = '',                     # каталог файловой базы (вместо -Server и -InfoBase)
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

if (-not $InfoBase -and -not $Path) {
    'Укажите -InfoBase <имя ИБ> (серверная база, вместе с -Server) или -Path <каталог файловой базы>.'
    exit 2
}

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

# Файловая база: блокировки и сеансы из служебной базы 1Cv8tmp.1CD, которую платформа держит в каталоге базы,
# пока к ней кто-то подключен. Записи LOCK те же, что у COM-движка, плюс [10] PID процесса, [11] 'file',
# [12] номер таблицы хранения ссылки.
function Get-ViaFile {
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { throw "каталог не найден или недоступен" }
    $dir = (Resolve-Path -LiteralPath $Path).ProviderPath
    if (-not (Test-Path -LiteralPath (Join-Path $dir '1Cv8.1CD'))) { throw "в каталоге $dir нет 1Cv8.1CD — это не файловая база" }
    $name = Split-Path $dir -Leaf
    $recs = @(, @('FILEBASE', $dir, $name))
    $tmp = Join-Path $dir '1Cv8tmp.1CD'
    if (-not (Test-Path -LiteralPath $tmp)) { return [pscustomobject]@{ Records = $recs; Dir = $dir; NoSessions = $true } }
    if (-not ('V8OL.TmpDb' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'tmpdb.cs') }
    $users = $null; $locks = $null
    for ($try = 1; $try -le 3; $try++) {
        # платформа пишет в файл, пока мы читаем: при сбое разбора перечитать
        try {
            $db = New-Object V8OL.TmpDb $tmp
            try { $users = $db.Records('ACTIVEUSERS'); $locks = $db.Records('OBJECTLOCKS') } finally { $db.Dispose() }
            break
        } catch {
            # последний пользователь отключился, и платформа удалила файл
            if (-not (Test-Path -LiteralPath $tmp)) { return [pscustomobject]@{ Records = $recs; Dir = $dir; NoSessions = $true } }
            if ($try -eq 3) { throw }
            Start-Sleep -Milliseconds 300
        }
    }
    $sessions = @{}
    foreach ($u in $users) {
        if ($u['SEANCEID']) { $sessions[[V8OL.TmpDb]::LeGuid([byte[]]$u['SEANCEID'])] = $u }
    }
    foreach ($l in $locks) {
        $oid = [byte[]]$l['OBJECTID']; $src = [byte[]]$l['SOURCEID']
        $uuid = $ZERO; $typeNo = ''; $keyType = ''; $keyRefs = @(); $keyDates = @(); $cut = ''; $keyBody = ''
        if ($oid -and $oid.Length -eq 20) {
            $typeNo = [string](($oid[0] -shl 24) -bor ($oid[1] -shl 16) -bor ($oid[2] -shl 8) -bor $oid[3])
            $uuid = [V8OL.TmpDb]::RawUuid($oid, 4)
        } elseif ($oid -and $oid.Length -gt 0) {
            # Ключ записи регистра — текст: <ValueId типа ключа>,{…значения…}. Длиннее 256 байт платформа обрезает
            # до 252 и дописывает 4 байта хеша.
            $body = $oid
            if ($oid.Length -ge 256) { $body = $oid[0..($oid.Length - 5)]; $cut = '1' }
            $text = [Text.Encoding]::UTF8.GetString([byte[]]$body).TrimStart([char]0xFEFF)
            if ($text -match '^\s*([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}),') { $keyType = $Matches[1].ToLower() }
            # состав ключа для сравнения с регистрами: без первого УИД, без пробелов; обрезанный — до последней запятой
            $keyBody = ($text -replace '\s+', '') -replace '^[0-9a-fA-F-]{36},', ''
            if ($cut -and $keyBody.LastIndexOf(',') -gt 0) { $keyBody = $keyBody.Substring(0, $keyBody.LastIndexOf(',')) }
            foreach ($m in [regex]::Matches($text, '\{"#",[0-9a-fA-F-]{36},\d+:([0-9a-fA-F]{32})\}')) {
                $h = $m.Groups[1].Value.ToLower()
                if ($h -ne ('0' * 32)) { $keyRefs += $h.Substring(24, 8) + '-' + $h.Substring(20, 4) + '-' + $h.Substring(16, 4) + '-' + $h.Substring(0, 4) + '-' + $h.Substring(4, 12) }
            }
            foreach ($m in [regex]::Matches($text, '\{"D",(\d{14})\}')) {
                $v = $m.Groups[1].Value
                if ($v -ne '00010101000000') { $keyDates += '{0}.{1}.{2} {3}:{4}:{5}' -f $v.Substring(6, 2), $v.Substring(4, 2), $v.Substring(0, 4), $v.Substring(8, 2), $v.Substring(10, 2), $v.Substring(12, 2) }
            }
        }
        $sid = if ($src -and $src.Length -ge 16) { [V8OL.TmpDb]::RawUuid($src, 0) } else { '' }
        $info = ''
        if ($l['LOCKINFO']) { $info = [Text.Encoding]::UTF8.GetString([byte[]]$l['LOCKINFO']).TrimStart([char]0xFEFF) }
        # LOCKINFO: …{"<строка соединения>","<компьютер>",…{<сеанс>,1,"<приложение>",<…>,"<PID>",<пользователь>,"<имя>",…},<объект>}
        $app = ''; $procId = ''; $user = ''; $comp = ''
        if ($sid -and $info -match ('\{' + [regex]::Escape($sid) + ',\d+,"((?:[^"]|"")*)",[0-9a-fA-F-]{36},"(\d*)",[0-9a-fA-F-]{36},"((?:[^"]|"")*)"')) {
            $app = $Matches[1]; $procId = $Matches[2]; $user = $Matches[3].Replace('""', '"')
        }
        if ($info -match '\{"(?:[^"]|"")*","((?:[^"]|"")*)"') { $comp = $Matches[1].Replace('""', '"') }
        $descr = if ($typeNo) { "номер таблицы $typeNo" } elseif ($keyType) { 'ключ записи' } else { 'не ссылка' }
        $tail = @($procId, 'file', $typeNo, $keyType, ($keyRefs -join ','), ($keyDates -join ', '), $cut, $keyBody)
        $s = $sessions[$sid]
        if ($s) {
            $recs += , (@('LOCK', $uuid, $l['LOCKEDAT'], $descr, [string]$s['SEANCENUMB'], $s['USERNAME'], $s['HOSTNAME'], $s['APPID'], $s['CONNECTEDAT'], '') + $tail)
        } else {
            $recs += , (@('LOCK', $uuid, $l['LOCKEDAT'], $descr, '', $user, $comp, $app, '', '') + $tail)
        }
    }
    [pscustomobject]@{ Records = $recs; Dir = $dir; NoSessions = $false }
}

# Состав ключа записи без значений: ссылки «номер_таблицы:*», даты, строки, числа и булевы — «*».
function Get-KeySignature([string]$s) {
    $s = $s -replace '\s+', ''
    $s = $s -replace '\{"S","(?:[^"]|"")*"\}', '{"S",*}'
    $s = $s -replace '\{"D",\d{14}\}', '{"D",*}'
    $s = $s -replace '\{"N",-?[\d.]+\}', '{"N",*}'
    $s = $s -replace '\{"B",[01]\}', '{"B",*}'
    $s -replace '(\d+):[0-9a-fA-F]{32}', '$1:*'
}

function Write-Report($records, [string]$source) {
    $cl = $records | Where-Object { $_[0] -eq 'CLUSTER' } | Select-Object -First 1
    $fb = $records | Where-Object { $_[0] -eq 'FILEBASE' } | Select-Object -First 1
    $locks = @($records | Where-Object { $_[0] -eq 'LOCK' })
    $found = @{}
    foreach ($r in ($records | Where-Object { $_[0] -eq 'RESOLVED' })) { $found[$r[1]] = "$($r[2]): $($r[3])" }
    $sigs = @($records | Where-Object { $_[0] -eq 'REGSIG' } | ForEach-Object { [pscustomobject]@{ Sig = Get-KeySignature $_[1]; Name = $_[2] } })
    $notes = @($records | Where-Object { $_[0] -eq 'NOTE' } | ForEach-Object { $_[1] })
    $where = if ($fb) { "файловая, $($fb[1])" } else { "кластер $($cl[1]):$($cl[2])" }
    $base = if ($fb) { $fb[2] } else { $cl[3] }
    if (-not $locks.Count) {
        "Объектных блокировок в базе $base нет ($where, данные: $source)."
        return
    }
    "База $base, $where, объектных блокировок: $($locks.Count) (данные: $source)"
    $sorted = $locks | Sort-Object @{ Expression = { if ($_[4] -match '^\d+$') { [int]$_[4] } else { [int]::MaxValue } } }, @{ Expression = { $_[2] } }
    foreach ($l in $sorted) {
        ''
        $file = $l.Count -gt 11 -and $l[11] -eq 'file'
        $app = $APPS[$l[7]]; if (-not $app) { $app = $l[7] }
        $line = if ($l[4]) { "Сеанс $($l[4])" } elseif ($l[5]) { 'Сеанс ?' } else { '' }
        if ($line) {
            $line += " | $($l[5]) | $($l[6]) | $app"
            if ($l.Count -gt 10 -and $l[10]) {
                $line += " | процесс $($l[10])"
                # процесс с этого компьютера, которого уже нет: клиент упал, блокировку уберет следующее подключение к базе
                if ($file -and $l[6] -eq $env:COMPUTERNAME -and -not (Get-Process -Id ([int]$l[10]) -ErrorAction SilentlyContinue)) { $line += ' (уже завершен)' }
            }
            if ($l[8]) { $line += " | сеанс с $(Format-Time $l[8])" }
            if ($l[9]) { $line += ", последняя активность $(Format-Time $l[9])" }
            $line
        } else { 'Сеанс не указан' }
        "  блокировка с $(Format-Time $l[2])  [$($l[3])]"
        if ($l[1] -eq $ZERO) {
            if ($file -and $l.Count -gt 13 -and $l[13]) {
                $names = @()
                if ($l.Count -gt 17 -and $l[17] -and $sigs.Count) {
                    $ls = Get-KeySignature $l[17]
                    $names = @($sigs | Where-Object { $_.Sig.StartsWith($ls) -or $ls.StartsWith($_.Sig) } | ForEach-Object { $_.Name })
                }
                if ($names.Count -eq 1) { "  запись регистра $($names[0])" }
                elseif ($names.Count -gt 1) { "  запись одного из регистров с таким составом измерений: $($names -join ', ')" }
                else { "  запись регистра (тип ключа $($l[13]))" }
                $vals = @()
                foreach ($u in ($l[14] -split ',' | Where-Object { $_ })) { $vals += $(if ($found.ContainsKey($u)) { $found[$u] } else { $u }) }
                if ($l[15]) { $vals = @("дата $($l[15])") + $vals }
                if ($vals.Count) { '  в ключе: ' + ($vals -join '; ') }
                if ($l[16]) { '  (ключ длинный, платформа хранит его не целиком — значения могут быть неполными)' }
            }
            elseif ($file) { '  объект не ссылочный (запись регистра, константа и т. п.): какой именно, по блокировке не определить' }
            else { '  объект не ссылочный (запись регистра, константа и т. п.): консоль не сообщает, какой именно' }
            continue
        }
        if ($found.ContainsKey($l[1])) { "  $($found[$l[1]])" }
        elseif ($resolve -and -not ($notes | Where-Object { $_ -like 'Внешнее соединение*' })) { '  объект с этим УИД не найден (удалён после блокировки?)' }
        if ($file) { "  УИД $($l[1])" } else { "  УИД $($l[1]), в SQL: _IDRRef = $(Get-SqlRef $l[1])" }
    }
    foreach ($n in $notes) { ''; $n }
    if (-not $resolve) { ''; 'Чтобы увидеть сами объекты, добавьте -User и -Password (пользователь ИБ).' }
}

# --- файловая база
if ($Path) {
    try { $r = Get-ViaFile }
    catch { "Не удалось прочитать блокировки файловой базы ${Path}: $($_.Exception.Message)"; exit 1 }
    $recs = @($r.Records)
    if ($r.NoSessions) {
        "К базе $($recs[0][2]) сейчас никто не подключен (в $($r.Dir) нет 1Cv8tmp.1CD): объектных блокировок нет."
        exit 0
    }
    $lockRecs = @($recs | Where-Object { $_[0] -eq 'LOCK' })
    $uuids = @(@($lockRecs | Where-Object { $_[1] -ne $ZERO } | ForEach-Object { $_[1] }) +
        @($lockRecs | ForEach-Object { $_[14] -split ',' } | Where-Object { $_ }) | Select-Object -Unique)
    $hasKeys = [bool]($lockRecs | Where-Object { $_.Count -gt 17 -and $_[17] })
    if ($resolve -and ($uuids.Count -or $hasKeys)) {
        $cn = Get-Connector $(if ($ProgId) { $ProgId } else { 'V83.COMConnector' })
        if (-not $cn) { $recs += , @('NOTE', 'Объекты не определены: COM-коннектор не зарегистрирован') }
        else {
            $e = Invoke-Engine @{ mode = 'resolve'; file = $r.Dir; uuids = ($uuids -join ','); regsigs = $(if ($hasKeys) { '1' } else { '' }); usr = $User; pwd = $Password; progid = $cn.ProgId }
            $recs += @($e.Records | Where-Object { $_[0] -in 'RESOLVED', 'REGSIG', 'NOTE' })
            $err = $e.Records | Where-Object { $_[0] -eq 'ERROR' } | Select-Object -First 1
            if ($err) { $recs += , @('NOTE', "Объекты не определены: $($err[2])") }
        }
    }
    Write-Report $recs '1Cv8tmp.1CD'
    exit 0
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
