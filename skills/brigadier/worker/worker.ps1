# Внешний исполнитель бригадира для Windows: отдельный неинтерактивный `claude -p`,
# у которого только в его процессе подменён сервер на Anthropic-совместимый API провайдера
# Те же команды и тот же журнал, что у worker.sh
#
#   worker.ps1 set-key <провайдер>
#   worker.ps1 import-key <провайдер> [-FromFile <путь> | -FromLegacy]
#   worker.ps1 check [провайдер]
#   worker.ps1 watch [путь к журналу хода] — печатать ход исполнителя вживую
#   worker.ps1 run -Provider <имя> -Tier cheap|strong -Effort <уровень> -Mode read|write `
#                  -Dir <путь> -Brief <файл или -> [-Base <ref>] [-Budget <usd>] [-BashAllow "<шаблон>",…] [-AllowMainTree] [-OwnerApproved]
#   (потолок цены запуска — maxRunUsd из профиля; -Budget переопределяет его вручную)
#   (strong — только с -OwnerApproved: без него скрипт отказывает до любого запуска)
#   (write в основном дереве git: worktree и ветка brigadier/<время> создаются от -Base, по умолчанию HEAD)
#
# Ключ хранится в Диспетчере учётных данных Windows (Credential Manager), в аргументы процессов не попадает

[CmdletBinding()]
param(
    [Parameter(Position = 0)] [string] $Command,
    [Parameter(Position = 1)] [string] $ProviderPos,
    [string] $Provider,
    [string] $Tier,
    [string] $Effort,
    [ValidateSet('read', 'write')] [string] $Mode,
    [string] $Dir,
    [string] $Base,
    [string] $Budget,
    [string] $Brief,
    [string] $FromFile,
    [switch] $FromLegacy,
    [string[]] $BashAllow = @(),
    [switch] $AllowMainTree,
    [switch] $OwnerApproved
)

$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$UserProvidersDir = if ($env:BRIGADIER_WORKER_PROVIDERS) { $env:BRIGADIER_WORKER_PROVIDERS } else { Join-Path $env:APPDATA 'brigadier-worker\providers' }
# Журнал: переменная окружения BRIGADIER_WORKER_LOG, затем logFile профиля, затем этот путь
$DefaultLogFile = Join-Path $env:LOCALAPPDATA 'brigadier-worker\runs.jsonl'
$CheckTimeoutSec = 30
$CheckMaxTokens = 64
$PricesStaleDays = 30
# Повторы одного HTTP-запроса check: временный сбой сети и временный HTTP-код повторяются ограниченно.
# Именованные настройки профиля (retry.attempts, retry.baseDelaySec, retry.maxDelaySec) сильнее умолчаний;
# умолчания безопасные: не больше трёх повторов и короткие паузы. Обычный успешный запрос не меняется.
$DefaultRetryAttempts = 4
$DefaultRetryBaseDelaySec = 2
$DefaultRetryMaxDelaySec = 30
# Жёсткий предел повторов: бесконечный цикл запрещён даже с щедрым профилем
$RetryAttemptsLimit = 10
# Доля случайного разброса паузы: параллельные запуски не повторяют запрос одновременно
$RetryJitter = 0.2
# Временные HTTP-коды: 408, 429 и 5xx из списка; остальные 4xx постоянные и не повторяются
$RetryableHttpStatus = @(408, 429, 500, 502, 503, 504)
# Знаков на токен для оценки выхода по тексту потока (usage в потоке отдаёт output_tokens=0); берётся с запасом вниз
$CharsPerToken = 2.5
# Вход в токенах без единого вызова записи (Edit/Write/MultiEdit) выше порога — признак чтения по кругу
$ReadLoopInputTokens = 2000000
# Секунд без единого события usage: провайдер мог списать деньги, а счёт по потоку не идёт — дальше ждать нечего
$NoUsageSec = 180
$DefaultEnvFile = if ($env:BRIGADIER_WORKER_ENV_FILE) { $env:BRIGADIER_WORKER_ENV_FILE } else { Join-Path $HOME '.vibe\.env' }
$LegacyServicePrefix = 'brigadir-'
$CurrentServicePrefix = 'brigadier-'
$ClaudeBin = if ($env:BRIGADIER_WORKER_CLAUDE) { $env:BRIGADIER_WORKER_CLAUDE } else { 'claude' }

# Каталог временных worktree режима write; ветка исполнителя — brigadier/<время>
$WorktreesRoot = if ($env:BRIGADIER_WORKER_WORKTREES) { $env:BRIGADIER_WORKER_WORKTREES } else { Join-Path ([IO.Path]::GetTempPath()) 'brigadier-worktrees' }
$BranchPrefix = 'brigadier'

# Состояние запуска и признак записи в журнал — в script scope: обработчик Ctrl+C живёт вне Invoke-Run
# Без признака снятие добавило бы вторую строку к уже записанной
$script:JournalWritten = $false
$script:RunState = $null

$ReadAllowed = 'Read,Grep,Glob,Bash(ls *),Bash(pwd),Bash(wc *),Bash(rg *),Bash(grep *),Bash(git status*),Bash(git log*),Bash(git diff*),Bash(git show*),Bash(git ls-files*),Bash(git blame*)'
$ReadDenied = 'Edit,Write,NotebookEdit,WebFetch,WebSearch,Agent,Task'
$WriteAllowed = "$ReadAllowed,Edit,Write"
$WriteDenied = 'NotebookEdit,WebFetch,WebSearch,Agent,Task,Bash(git commit*),Bash(git push*),Bash(git reset*),Bash(git checkout*),Bash(git clean*),Bash(git rebase*),Bash(git merge*),Bash(rm *),Bash(del *),Bash(Remove-Item*)'
$WorkerPrompt = 'Ты внешний исполнитель: делай задачу из брифа сам, никому её не передавай и субагентов не запускай. Не коммить и не пушь. В конце дай короткий итог: что сделано, что проверено, что не удалось.'

# Событие состояния сессии в движке VibeMemory: тихо и необязательно, у самого исполнителя не срабатывает
# Фаза до итога: check — падение через Stop-Worker сообщает check-failed;
# run с RunId — модель запущена, падение сообщает run-failed
$script:EventActive = ''
$script:RunId = ''

function Write-BrigadierEvent([string[]] $EventArgs) {
    if ($env:BRIGADIER_WORKER -eq '1') { return }
    $exe = Get-Command vibememory -ErrorAction SilentlyContinue
    if (-not $exe) { return }
    try { & $exe.Source brigadier event @EventArgs 2>&1 | Out-Null } catch { }
}

# Квитанция запуска: независимый след в ${env:VIBEMEMORY_DIR:-$HOME/.vibememory}/brigadier-receipts.jsonl
# Пишется на выходе check/run из finally; ошибка записи worker не валит
$script:ReceiptActive = $false
$script:ReceiptKind = ''
$script:ReceiptVerdict = 'failed'
$script:ReceiptReason = $null
$script:ReceiptModel = $null
$script:ReceiptCwd = ''

function Get-ReceiptPath {
    $base = if ($env:VIBEMEMORY_DIR) { $env:VIBEMEMORY_DIR } else { Join-Path $HOME '.vibememory' }
    return Join-Path $base 'brigadier-receipts.jsonl'
}

function Start-Receipt([string] $Kind, [string] $Cwd, [string] $Model) {
    $script:ReceiptKind = $Kind
    $script:ReceiptCwd = $Cwd
    $script:ReceiptModel = $Model
    $script:ReceiptVerdict = 'failed'
    $script:ReceiptReason = $null
    $script:ReceiptActive = $true
}

function Write-PendingReceipt {
    if (-not $script:ReceiptActive) { return }
    $script:ReceiptActive = $false
    $kind = $script:ReceiptKind; $verdict = $script:ReceiptVerdict
    $reason = $script:ReceiptReason; $model = $script:ReceiptModel; $cwd = $script:ReceiptCwd
    try {
        $path = Get-ReceiptPath
        $dir = Split-Path -Parent $path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        if (-not $cwd) { $cwd = (Get-Location).Path }
        $line = [ordered]@{
            ts = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
            cwd = $cwd
            kind = $kind
            verdict = $verdict
            reason = $(if ($reason) { [string]$reason } else { $null })
            model = $(if ($model) { [string]$model } else { $null })
            pid = $PID
        } | ConvertTo-Json -Compress
        [IO.File]::AppendAllText($path, $line + "`n", (New-Object Text.UTF8Encoding($false)))
    } catch { [Console]::Error.WriteLine("квитанция не записана: $($_.Exception.Message)") }
}

function Stop-Worker([string] $Message) {
    # Причина отказа остаётся в квитанции: событие движка может и не дойти
    if ($script:ReceiptActive) { $script:ReceiptReason = $Message }
    switch ($script:EventActive) {
        'check' {
            $script:EventActive = ''
            Write-BrigadierEvent @('check-failed', '--reason', $Message)
        }
        'run' {
            if ($script:RunId) {
                $script:EventActive = ''
                Write-BrigadierEvent @('run-failed', '--run-id', $script:RunId, '--reason', $Message)
            }
        }
    }
    [Console]::Error.WriteLine("ошибка: $Message")
    exit 1
}

# Доступ к Credential Manager через advapi32: ни одной команды с ключом в аргументах
if (-not ('BrigadierCred' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class BrigadierCred {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct CREDENTIAL {
        public uint Flags; public uint Type; public string TargetName; public string Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint CredentialBlobSize; public IntPtr CredentialBlob; public uint Persist;
        public uint AttributeCount; public IntPtr Attributes; public string TargetAlias; public string UserName;
    }
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredRead(string target, uint type, uint flags, out IntPtr cred);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredWrite(ref CREDENTIAL cred, uint flags);
    [DllImport("advapi32.dll")]
    private static extern void CredFree(IntPtr cred);
    private const uint CRED_TYPE_GENERIC = 1;
    private const uint CRED_PERSIST_LOCAL_MACHINE = 2;
    public static string Read(string target) {
        IntPtr p;
        if (!CredRead(target, CRED_TYPE_GENERIC, 0, out p)) return null;
        try {
            CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
            if (c.CredentialBlobSize == 0) return null;
            return Marshal.PtrToStringUni(c.CredentialBlob, (int)c.CredentialBlobSize / 2);
        } finally { CredFree(p); }
    }
    public static void Write(string target, string user, string secret) {
        byte[] bytes = Encoding.Unicode.GetBytes(secret);
        IntPtr blob = Marshal.AllocHGlobal(bytes.Length);
        try {
            Marshal.Copy(bytes, 0, blob, bytes.Length);
            CREDENTIAL c = new CREDENTIAL();
            c.Type = CRED_TYPE_GENERIC; c.TargetName = target; c.UserName = user;
            c.CredentialBlobSize = (uint)bytes.Length; c.CredentialBlob = blob; c.Persist = CRED_PERSIST_LOCAL_MACHINE;
            if (!CredWrite(ref c, 0)) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        } finally { Marshal.FreeHGlobal(blob); }
    }
}
'@
}

function Find-Profile([string] $Name) {
    if ($Name -notmatch '^[a-z0-9][a-z0-9-]*$') { Stop-Worker 'имя провайдера: строчные латинские буквы, цифры и дефис' }
    $user = Join-Path $UserProvidersDir "$Name.json"
    $own = Join-Path (Join-Path $ScriptDir 'providers') "$Name.json"
    if (Test-Path -LiteralPath $user) { return $user }
    if (Test-Path -LiteralPath $own) { return $own }
    Stop-Worker "нет профиля провайдера «$Name» (искал в $UserProvidersDir и $ScriptDir\providers)"
}

function Read-Profile([string] $Path) {
    Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
}

# Каталог журналов хода: переменная сильнее, затем liveDir профиля, затем соседний с каталогом worktree
# Пустой профиль допустим: тогда остаются переменная и тот же запасной путь
function Get-LiveRoot([string] $ProfileName) {
    if ($env:BRIGADIER_WORKER_LIVE) { return $env:BRIGADIER_WORKER_LIVE }
    $prof = $null
    if ($ProfileName) {
        $user = Join-Path $UserProvidersDir "$ProfileName.json"
        $own = Join-Path (Join-Path $ScriptDir 'providers') "$ProfileName.json"
        if (Test-Path -LiteralPath $user) { $prof = Read-Profile $user }
        elseif (Test-Path -LiteralPath $own) { $prof = Read-Profile $own }
    }
    $live = $null
    $wt = $WorktreesRoot
    if ($prof) {
        if ($prof.liveDir) {
            $live = [Environment]::ExpandEnvironmentVariables([string]$prof.liveDir)
            if ($live -match '^~[\\/]') { $live = Join-Path $HOME $live.Substring(2) }
        }
        if (-not $env:BRIGADIER_WORKER_WORKTREES -and $prof.worktreesDir) {
            $wt = [Environment]::ExpandEnvironmentVariables([string]$prof.worktreesDir)
            if ($wt -match '^~[\\/]') { $wt = Join-Path $HOME $wt.Substring(2) }
        }
    }
    if ($live) { return $live }
    return (Join-Path (Split-Path -Parent $wt) 'live')
}

# Не чистим корень, домашний каталог и верхние каталоги тома: там могут лежать чужие журналы
function Test-LiveRootSafe([string] $Root) {
    if (-not $Root) { return $false }
    $full = [IO.Path]::GetFullPath($Root).TrimEnd([char[]]@('\', '/'))
    $rootPath = [IO.Path]::GetPathRoot($Root).TrimEnd([char[]]@('\', '/'))
    if ($full -eq $rootPath) { return $false }
    if ($full -eq [IO.Path]::GetFullPath([string]$HOME).TrimEnd([char[]]@('\', '/'))) { return $false }
    if ($full -match '^/Volumes/[^/]+$') { return $false }
    return $true
}

# Уборка журналов хода старше недели: только в своём каталоге и только по своей маске
function Clear-OldLive([string] $Root) {
    if (-not (Test-LiveRootSafe $Root)) { return }
    if (-not (Test-Path -LiteralPath $Root)) { return }
    $limit = (Get-Date).AddDays(-7)
    Get-ChildItem -LiteralPath $Root -Filter '2*-*.log' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt $limit } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

# Ключ: переменная окружения, затем Credential Manager
function Read-Key($Prof) {
    $fromEnv = [Environment]::GetEnvironmentVariable($Prof.secret.env)
    if ($fromEnv) { return $fromEnv }
    $stored = [BrigadierCred]::Read($Prof.secret.service)
    if ($stored) { return $stored }
    return ''
}

# Имя записи по прежней схеме (до переименования навыка); совпадает с текущим, если сервис профиля не по схеме навыка
function Get-LegacyService([string] $Service) {
    if ($Service.StartsWith($CurrentServicePrefix)) { return $LegacyServicePrefix + $Service.Substring($CurrentServicePrefix.Length) }
    return $Service
}

# Есть ли ключ под прежним именем: тогда он молча не читается, а владельцу говорится про import-key
function Write-LegacyKeyHint($Prof, [string] $Name) {
    $legacy = Get-LegacyService $Prof.secret.service
    if ($legacy -eq $Prof.secret.service) { return }
    if ([BrigadierCred]::Read($legacy)) {
        [Console]::Error.WriteLine("найден ключ под старым именем ($legacy) — выполни import-key: worker.ps1 import-key $Name")
    }
}

# Запись ключа в Credential Manager: значение идёт через память процесса, в аргументы не попадает
function Save-Key($Prof, [string] $Plain) {
    if (-not $Plain) { Stop-Worker 'пустой ключ' }
    [BrigadierCred]::Write($Prof.secret.service, $env:USERNAME, $Plain)
}

function Invoke-SetKey([string] $Name) {
    if (-not $Name) { Stop-Worker 'нужно имя провайдера: worker.ps1 set-key <провайдер>' }
    $prof = Read-Profile (Find-Profile $Name)
    $secure = Read-Host -AsSecureString 'Вставьте ключ и нажмите Enter (ввод не отображается)'
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try {
        Save-Key $prof ([Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr))
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
    Write-Output "ключ положен в Credential Manager ($($prof.secret.service))"
}

# Значение переменной из .env: KEY=value, export KEY=value, кавычки снимаются, комментарии пропускаются
function Read-EnvFileValue([string] $Path, [string] $KeyName) {
    $value = $null
    foreach ($raw in Get-Content -LiteralPath $Path -Encoding UTF8) {
        $line = $raw.Trim()
        if (-not $line -or $line.StartsWith('#')) { continue }
        if ($line -match '^export\s+') { $line = $line -replace '^export\s+', '' }
        $eq = $line.IndexOf('=')
        if ($eq -lt 1 -or $line.Substring(0, $eq).Trim() -ne $KeyName) { continue }
        $val = $line.Substring($eq + 1).Trim()
        if ($val.Length -ge 2 -and $val[0] -eq $val[$val.Length - 1] -and ($val[0] -eq '"' -or $val[0] -eq "'")) {
            $val = $val.Substring(1, $val.Length - 2)
        } else {
            $cut = $val.IndexOf(' #')
            if ($cut -ge 0) { $val = $val.Substring(0, $cut).TrimEnd() }
        }
        $value = $val
    }
    return $value
}

# Перенос уже имеющегося ключа в хранилище: из переменной окружения keyEnv и файлов .env
function Invoke-ImportKey([string] $Name) {
    if (-not $Name) { Stop-Worker 'нужно имя провайдера: worker.ps1 import-key <провайдер> [-FromFile <путь> | -FromLegacy]' }
    $prof = Read-Profile (Find-Profile $Name)
    $keyEnv = $prof.keyEnv
    if (-not $keyEnv) { Stop-Worker 'в профиле нет keyEnv (имя переменной, под которой ключ обычно лежит)' }
    if ($FromFile -and $FromLegacy) { Stop-Worker '-FromFile и -FromLegacy вместе не задаются' }
    $sources = @()
    if ($FromFile) {
        if (-not (Test-Path -LiteralPath $FromFile -PathType Leaf)) { Stop-Worker "нет файла $FromFile" }
        $v = Read-EnvFileValue $FromFile $keyEnv
        if ($v) { $sources += [pscustomobject]@{ Label = "$FromFile ($keyEnv)"; Value = $v } }
    } else {
        $v = [Environment]::GetEnvironmentVariable($keyEnv)
        if ($v -and -not $FromLegacy) { $sources += [pscustomobject]@{ Label = "переменная окружения $keyEnv"; Value = $v } }
        if ((Test-Path -LiteralPath $DefaultEnvFile -PathType Leaf) -and -not $FromLegacy) {
            $v = Read-EnvFileValue $DefaultEnvFile $keyEnv
            if ($v) { $sources += [pscustomobject]@{ Label = "$DefaultEnvFile ($keyEnv)"; Value = $v } }
        }
        $legacy = Get-LegacyService $prof.secret.service
        if ($legacy -ne $prof.secret.service) {
            $v = [BrigadierCred]::Read($legacy)
            if ($v) { $sources += [pscustomobject]@{ Label = "старая запись хранилища ($legacy)"; Value = $v } }
        }
    }
    $distinct = @($sources | ForEach-Object { $_.Value } | Select-Object -Unique)
    if ($distinct.Count -eq 0) {
        $where = if ($FromFile) { "в $FromFile нет $keyEnv" } elseif ($FromLegacy) { 'старой записи хранилища нет' } else { "ключ $keyEnv не найден ни в переменной окружения, ни в $DefaultEnvFile, ни в старой записи хранилища" }
        [Console]::Error.WriteLine("import-key: $where")
        [Console]::Error.WriteLine("Положите ключ вручную: worker.ps1 set-key $Name")
        exit 1
    }
    if ($distinct.Count -gt 1) {
        [Console]::Error.WriteLine('import-key: найдено несколько разных значений ключа, источники:')
        foreach ($src in $sources) { [Console]::Error.WriteLine("  $($src.Label)") }
        [Console]::Error.WriteLine("Укажите нужный файл (-FromFile <путь>) или прежнюю запись хранилища (-FromLegacy): worker.ps1 import-key $Name …")
        exit 1
    }
    Save-Key $prof $distinct[0]
    Write-Output "import-key: источник — $($sources[0].Label); ключ положен в Credential Manager ($($prof.secret.service))"
    Invoke-Check $Name
}

# Предупреждение, если цены в профиле не проверялись дольше PricesStaleDays
function Write-PricesAgeWarning($Prof, [string] $Name) {
    if (-not $Prof.prices) { Write-Output "check: $Name — в профиле нет prices, стоимость будет неизвестна"; return }
    $checked = [datetime]::MinValue
    if (-not [datetime]::TryParseExact([string]$Prof.pricesCheckedAt, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, 'None', [ref]$checked)) {
        Write-Output "check: $Name — нет корректной pricesCheckedAt — обнови цены"; return
    }
    $age = [int]((Get-Date).Date - $checked.Date).TotalDays
    if ($age -gt $PricesStaleDays) { Write-Output "check: $Name — цены проверены $age дней назад — обнови" }
}

# --- Повторы одного HTTP-запроса check ---
# Временный HTTP-код: 408, 429 и 5xx из списка; остальные 4xx постоянные и не повторяются
function Test-TransientHttp([int] $Status) {
    return ($RetryableHttpStatus -contains $Status)
}

# Настройки повторов из профиля с безопасными умолчаниями: попытки, базовая пауза и верхний предел паузы
function Get-RetrySettings($Prof) {
    $attempts = $DefaultRetryAttempts
    $base = [double]$DefaultRetryBaseDelaySec
    $cap = [double]$DefaultRetryMaxDelaySec
    if ($Prof -and $Prof.retry) {
        $raw = "$($Prof.retry.attempts)".Trim()
        $parsed = 0
        if ($raw -and [int]::TryParse($raw, [ref]$parsed) -and $parsed -ge 1) { $attempts = [int][Math]::Min($parsed, $RetryAttemptsLimit) }
        $raw = "$($Prof.retry.baseDelaySec)".Trim()
        $seconds = 0.0
        if ($raw -and [double]::TryParse($raw, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$seconds) -and $seconds -gt 0) { $base = $seconds }
        $raw = "$($Prof.retry.maxDelaySec)".Trim()
        $seconds = 0.0
        if ($raw -and [double]::TryParse($raw, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$seconds) -and $seconds -gt 0) { $cap = $seconds }
    }
    return @{ Attempts = [int][Math]::Min($attempts, $RetryAttemptsLimit); Base = $base; Cap = $cap }
}

# Пауза перед повтором: Retry-After, иначе exponential backoff с небольшим jitter, не выше предела
function Get-RetryDelay([int] $Attempt, [double] $Base, [double] $Cap, $Hint) {
    if ($null -ne $Hint -and "$Hint" -ne '') {
        $delay = [double]$Hint
    } else {
        $factor = 1.0 + (Get-Random -Minimum (-1.0 * $RetryJitter) -Maximum $RetryJitter)
        $delay = $Base * [Math]::Pow(2, [Math]::Max($Attempt - 1, 0)) * $factor
    }
    return [Math]::Max([Math]::Min($delay, $Cap), 0.0)
}

# Retry-After в секундах: число секунд или HTTP-дата; $null — заголовка нет или он не разобран
function Get-RetryAfterSeconds($Response) {
    if (-not $Response) { return $null }
    $raw = $null
    try { $raw = @($Response.Headers['Retry-After'])[0] } catch { $raw = $null }
    if (-not $raw) { return $null }
    $raw = ([string]$raw).Trim()
    if (-not $raw) { return $null }
    $seconds = 0.0
    if ([double]::TryParse($raw, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$seconds)) {
        return [Math]::Max($seconds, 0.0)
    }
    $moment = [datetime]::MinValue
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParse($raw, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$moment)) {
        return [Math]::Max(($moment - (Get-Date).ToUniversalTime()).TotalSeconds, 0.0)
    }
    return $null
}

# Класс временного сбоя запроса: только тип сбоя, без тел ответов, без ключа и без промптов.
# $null — сбой постоянный, повторять нельзя.
function Get-TransientClass($Exception) {
    if (-not $Exception) { return $null }
    $status = 0
    try { if ($Exception.Response) { $status = [int]$Exception.Response.StatusCode } } catch { $status = 0 }
    if ($status -gt 0) {
        if (Test-TransientHttp $status) { return "HTTP $status" }
        return $null
    }
    if ($Exception -is [System.TimeoutException]) { return 'TimeoutError' }
    if ($Exception.InnerException -is [System.TimeoutException]) { return 'TimeoutError' }
    if ($Exception -is [System.Threading.Tasks.TaskCanceledException]) { return 'TimeoutError' }
    if ($Exception -is [System.Net.WebException]) {
        switch ("$($Exception.Status)") {
            'Timeout' { return 'TimeoutError' }
            'ConnectFailure' { return 'ConnectionError' }
            'NameResolutionFailure' { return 'URLError' }
            'ConnectionClosed' { return 'URLError' }
            'ReceiveFailure' { return 'URLError' }
            'SendFailure' { return 'URLError' }
        }
        if ($Exception.InnerException -is [System.Net.Sockets.SocketException]) { return 'URLError' }
        return $null
    }
    if ($Exception.InnerException -is [System.Net.Sockets.SocketException]) { return 'URLError' }
    if ($Exception -is [System.Net.Http.HttpRequestException]) { return 'URLError' }
    return $null
}

# Короткий запрос напрямую к API: проверяет и ключ, и адрес, и модель
function Invoke-Check([string] $Name) {
    if (-not $Name) { $Name = 'deepseek' }
    $script:EventActive = 'check'
    Start-Receipt 'check' (Resolve-Path -LiteralPath '.').Path $null
    try {
        $prof = Read-Profile (Find-Profile $Name)
        $key = Read-Key $prof
        if (-not $key) {
            [Console]::Error.WriteLine("check: $Name — ключ не найден (Credential Manager или переменная окружения)")
            Write-LegacyKeyHint $prof $Name
            $script:EventActive = ''
            $script:ReceiptReason = "ключ провайдера «$Name» не найден"
            Write-BrigadierEvent @('check-failed', '--reason', "ключ провайдера «$Name» не найден")
            exit 1
        }
        $model = $prof.tiers.cheap.model
        $script:ReceiptModel = $model
        $body = @{ model = $model; max_tokens = $CheckMaxTokens; messages = @(@{ role = 'user'; content = 'ответь одним словом: ок' }) } | ConvertTo-Json -Depth 5
        $headers = @{ 'x-api-key' = $key; 'anthropic-version' = '2023-06-01' }
        # Ограниченные повторы одного запроса: настройки профиля с безопасными умолчаниями
        $settings = Get-RetrySettings $prof
        $attempts = [int]$settings.Attempts
        $started = Get-Date
        $attempt = 1
        $answered = $false
        $lastReason = ''
        while ($true) {
            $hint = $null
            try {
                $null = Invoke-RestMethod -Method Post -Uri "$($prof.baseUrl)/v1/messages" -Headers $headers -ContentType 'application/json' `
                    -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec $CheckTimeoutSec
                $answered = $true
                $lastReason = ''
                break
            } catch {
                $ex = $_.Exception
                $kind = Get-TransientClass $ex
                if (-not $kind) {
                    # Постоянная ошибка: причина сразу, повторов нет
                    $status = 0
                    try { if ($ex.Response) { $status = [int]$ex.Response.StatusCode } } catch { $status = 0 }
                    if ($status -gt 0) { $lastReason = "HTTP $status" } else { $lastReason = 'постоянный сбой ' + $ex.GetType().Name }
                    break
                }
                $lastReason = $kind
                if ($kind -like 'HTTP *') { $hint = Get-RetryAfterSeconds $ex.Response }
                if ($attempt -ge $attempts) { break }
                $delay = Get-RetryDelay -Attempt $attempt -Base ([double]$settings.Base) -Cap ([double]$settings.Cap) -Hint $hint
                $note = if ($null -ne $hint) { ' (Retry-After)' } else { '' }
                $elapsed = [int]((Get-Date) - $started).TotalSeconds
                # Журнал повтора: номер попытки, прошедшее время и класс ошибки — без ключа, брифа и ответов
                [Console]::Error.WriteLine(("повтор {0}/{1}: {2} · прошло {3}с · пауза {4:N1}с{5}" -f ($attempt + 1), $attempts, $kind, $elapsed, $delay, $note))
                if ($delay -gt 0) { Start-Sleep -Milliseconds ([int][Math]::Round($delay * 1000)) }
                $attempt += 1
            }
        }
        if ($answered) {
            Write-Output "check: $Name — ключ найден, сервер отвечает (модель $model)"
            Write-PricesAgeWarning $prof $Name
            $script:EventActive = ''
            $script:ReceiptVerdict = 'ok'
            Write-BrigadierEvent @('check-ok')
            exit 0
        }
        # После исчерпания — последняя причина и число сделанных попыток
        $failReason = "сервер не ответил успехом ($lastReason); попыток: $attempt"
        [Console]::Error.WriteLine("check: $Name — $failReason")
        $script:EventActive = ''
        $script:ReceiptReason = $failReason
        Write-BrigadierEvent @('check-failed', '--reason', $failReason)
        exit 1
    } catch {
        if (-not $script:ReceiptReason) { $script:ReceiptReason = $_.Exception.Message }
        throw
    } finally {
        Write-PendingReceipt
    }
}

# Итог write-запуска: правки исполнителя — одним коммитом в ветку worktree, затем путь, ветка, дифф и команда уборки
# Worktree не удаляется: его принимает бригадир
function Write-WorktreeResult($wt, $branch, $base, $title, $repo) {
    $diffFile = "$wt.diff"
    if (& git -C $wt status --porcelain 2>$null) {
        & git -C $wt add -A *> $null
        & git -C $wt commit -q -m "brigadier: $title" *> $null
        if ($LASTEXITCODE -ne 0) { [Console]::Error.WriteLine("worktree: коммит правок не удался — правки лежат в $wt без коммита") }
    }
    $diffText = (& git -C $wt diff $base HEAD 2>$null) -join "`n"
    [IO.File]::WriteAllText($diffFile, $diffText, (New-Object Text.UTF8Encoding($false)))
    Write-Output '---'
    Write-Output "worktree: $wt"
    Write-Output "ветка: $branch (от $base)"
    Write-Output "полный дифф: $diffFile"
    & git -C $wt diff --stat $base HEAD 2>$null
    if (-not $diffText) { Write-Output 'изменений нет' }
    Write-Output "влить: git -C $repo merge $branch"
    Write-Output "убрать после приёмки: git -C $repo worktree remove --force $wt; git -C $repo branch -D $branch; Remove-Item $diffFile"
}

# Запуск claude с разбором потока и потолком цены в настоящих долларах провайдера
# Счётчик самого claude (--max-budget-usd) считает по ценам Claude и обрывает чужую модель в ~30 раз раньше, поэтому
# потолок считается здесь: вход — точный usage сообщений, выход — оценка по длине текста (usage потока отдаёт 0)
# Обрыв — taskkill всего дерева процессов (SIGTERM на Windows нет)
function Invoke-ClaudeStream([string] $Exe, [string] $ArgLine, [string] $BriefFile, $Price, $Cap, [string] $ErrFile, [hashtable] $State, [string] $LiveFile) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = $ArgLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $proc = [Diagnostics.Process]::Start($psi)
    # Процесс и счётчики видны обработчику снятия: по ним считается цена на момент сигнала
    $State.proc = $proc
    $startTime = Get-Date
    # Журнал хода: одна строка на событие и сразу на диск, чтобы читался хвостом во время запуска
    $liveWriter = $null
    if ($LiveFile) {
        try { $liveWriter = [IO.File]::AppendText($LiveFile) } catch { $liveWriter = $null }
    }
    function Write-LiveLine([string] $Line) {
        # Ошибка записи журнала не должна ронять запуск
        if (-not $liveWriter) { return }
        try { $liveWriter.WriteLine($Line); $liveWriter.Flush() } catch { }
    }
    $errTask = $proc.StandardError.ReadToEndAsync()
    $briefBytes = [IO.File]::ReadAllBytes($BriefFile)
    $proc.StandardInput.BaseStream.Write($briefBytes, 0, $briefBytes.Length)
    $proc.StandardInput.Close()

    $msgs = @{}      # id сообщения -> @(вход с промахом кэша, вход из кэша); usage повторяется в каждом блоке сообщения
    $texts = [ordered]@{}
    $seen = @{}
    $outChars = 0
    $thinkTokens = 0
    $wrote = $false    # был ли хоть один вызов инструмента записи
    $result = $null
    $usageSeen = $false  # было ли событие с usage: без него стоимость неизвестна, а не нулевая
    $noUsage = $false    # сторож не дождался usage и оборвал запуск
    $usageDeadline = (Get-Date).AddSeconds($NoUsageSec)
    $State.msgs = $msgs
    $State.usageSeen = $false
    $over = $false
    function Get-Spent {
        $miss = 0; $hit = 0
        foreach ($v in $msgs.Values) { $miss += $v[0]; $hit += $v[1] }
        $out = [int]($outChars / $CharsPerToken) + $thinkTokens
        if (-not $Price) { return $null }
        return ($miss * [double]$Price.inputMiss + $hit * [double]$Price.inputHit + $out * [double]$Price.output) / 1e6
    }
    try {
        while ($true) {
            # Читаем строку короткими шагами: так сторож срабатывает и тогда, когда поток молчит
            try { $readTask = $proc.StandardOutput.ReadLineAsync() } catch { break }
            # Wait бросает при оборванном потоке: это конец чтения, а не ошибка запуска
            try {
                while (-not $readTask.Wait(200)) {
                    if (-not $usageSeen -and (Get-Date) -ge $usageDeadline) {
                        $noUsage = $true
                        & taskkill /T /F /PID $proc.Id 2>&1 | Out-Null
                        break
                    }
                }
            } catch { break }
            if ($noUsage) { break }
            if ($readTask.IsFaulted -or $readTask.IsCanceled) { break }
            $ln = $readTask.Result
            if ($null -eq $ln) { break }
            try { $ev = $ln | ConvertFrom-Json } catch { continue }
            if (-not $ev) { continue }
            if ($ev.type -eq 'result') {
                if ($ev.usage) { $usageSeen = $true; $State.usageSeen = $true }
                $result = $ev
                continue
            }
            if ($ev.type -eq 'assistant') {
                $m = $ev.message
                $mid = if ($m.id) { [string]$m.id } else { '?' }
                $u = $m.usage
                if ($u) { $usageSeen = $true; $State.usageSeen = $true }
                $msgs[$mid] = @(([int]$u.input_tokens + [int]$u.cache_creation_input_tokens), [int]$u.cache_read_input_tokens)
                foreach ($c in @($m.content)) {
                    $key = $mid + '|' + ($c | ConvertTo-Json -Compress -Depth 20)
                    if ($seen.ContainsKey($key)) { continue }
                    $seen[$key] = $true
                    if ($c.type -eq 'text') {
                        if (-not $texts.Contains($mid)) { $texts[$mid] = '' }
                        $texts[$mid] += [string]$c.text
                        $outChars += ([string]$c.text).Length
                        $lineText = ([string]$c.text -split "`r?`n")[0]
                        if ($lineText) {
                            $lineText = $lineText.Trim()
                            if ($lineText.Length -gt 160) { $lineText = $lineText.Substring(0, 160) + '…' }
                            Write-LiveLine ((Get-Date).ToString('HH:mm:ss') + ' · ' + $lineText)
                        }
                    } elseif ($c.type -eq 'tool_use') {
                        $outChars += ($c.input | ConvertTo-Json -Compress -Depth 20).Length
                        if ($c.name -in @('Edit', 'Write', 'MultiEdit')) { $wrote = $true }
                        # Аргумент — первое из знакомых полей; тела файлов и вывод инструментов сюда не попадают
                        $arg = ''
                        foreach ($f in @('file_path', 'path', 'pattern', 'command')) {
                            if ($null -ne $c.input.$f -and "$($c.input.$f)") { $arg = [string]$c.input.$f; break }
                        }
                        $arg = ($arg -replace '\s+', ' ').Trim()
                        if ($arg.Length -gt 120) { $arg = $arg.Substring(0, 120) + '…' }
                        $name = if ($c.name) { [string]$c.name } else { '?' }
                        Write-LiveLine ((Get-Date).ToString('HH:mm:ss') + " → $name $arg")
                    }
                }
            } elseif ($ev.type -eq 'system' -and $ev.subtype -eq 'thinking_tokens') {
                $thinkTokens += [int]$ev.estimated_tokens_delta
            } else { continue }
            # Снимок для обработчика снятия: сигнал может прийти в любой момент
            $State.outChars = $outChars
            $State.thinkTokens = $thinkTokens
            $State.wrote = $wrote
            if ($null -ne $Cap -and -not $over -and -not $result) {
                $spent = Get-Spent
                if ($null -ne $spent -and $spent -gt $Cap) {
                    $over = $true
                    & taskkill /T /F /PID $proc.Id 2>&1 | Out-Null
                }
            }
        }
    } finally {
        if (-not $proc.HasExited) { & taskkill /T /F /PID $proc.Id 2>&1 | Out-Null }
        $proc.WaitForExit()
    }
    [IO.File]::WriteAllText($ErrFile, [string]$errTask.Result, (New-Object Text.UTF8Encoding($false)))

    $miss = 0; $hit = 0
    foreach ($v in $msgs.Values) { $miss += $v[0]; $hit += $v[1] }
    $out = [int]($outChars / $CharsPerToken) + $thinkTokens
    $exact = $false; $counter = $null; $isError = $false
    $text = if ($texts.Count -gt 0) { [string]@($texts.Values)[-1] } else { '' }
    if ($result) {
        $u = $result.usage
        if ($u) {
            $miss = [int]$u.input_tokens + [int]$u.cache_creation_input_tokens
            $hit = [int]$u.cache_read_input_tokens
            $out = [int]$u.output_tokens
            $exact = $true
        }
        $counter = if ($result.total_cost_usd) { [double]$result.total_cost_usd } else { 0.0 }
        $isError = [bool]$result.is_error
        if ($result.result) { $text = [string]$result.result }
    }
    $verdict = if ($over) { 'упёрся в бюджет' } elseif ($noUsage -and -not $usageSeen) { 'нет счёта токенов' } elseif (-not $result -or $isError) { 'ошибка' } else { 'успех' }
    # Чтение по кругу: вход перевалил порог, а записи не было ни одной
    $readLoop = (($miss + $hit) -gt $ReadLoopInputTokens) -and -not $wrote
    # Нет ни одного usage — стоимость неизвестна: нулём её писать нельзя, провайдер мог списать деньги
    $cost = $null
    if ($usageSeen -and $Price) { $cost = ($miss * [double]$Price.inputMiss + $hit * [double]$Price.inputHit + $out * [double]$Price.output) / 1e6 }
    if ($liveWriter) {
        $finish = if ($verdict -eq 'успех') { 'успех' } else { 'ошибка' }
        $costText = if ($null -eq $cost) { 'цена неизвестна' } elseif ($exact) { ('${0:N4}' -f $cost) } else { ('~${0:N4}' -f $cost) }
        $secs = [int]((Get-Date) - $startTime).TotalSeconds
        Write-LiveLine ((Get-Date).ToString('HH:mm:ss') + " ■ итог: $finish · $costText · $secs с")
        try { $liveWriter.Dispose() } catch { }
        $liveWriter = $null
    }
    return @{
        result = $text; verdict = $verdict; partial = ($over -or ($noUsage -and -not $usageSeen) -or -not $result); tokMiss = $miss; tokHit = $hit; tokOut = $out
        exact = $exact; costUsd = $cost; costKnown = ($null -ne $cost); noUsage = (-not $usageSeen)
        counter = $counter; exitCode = $proc.ExitCode; readLoop = $readLoop
    }
}

# Строка журнала без текста брифа; общая для обычного итога и снятого запуска
# State хранит снимок счётчиков и всё для строки, поэтому обработчик Ctrl+C обходится без Invoke-Run
function Write-RunLog {
    param([hashtable] $State, [string] $Verdict, [bool] $Partial, $Run)
    if ($script:JournalWritten) { return }
    $script:JournalWritten = $true
    if ($Run) {
        $tokensIn = $Run.tokMiss + $Run.tokHit; $tokensOut = $Run.tokOut
        $realCost = $Run.costUsd; $costKnown = [bool]$Run.costKnown; $exact = [bool]$Run.exact; $counter = $Run.counter; $readLoop = [bool]$Run.readLoop
    } else {
        # Снятие: вход точный по уже прочитанному, выход — оценка по длине текста, как и в обычном пути
        $miss = 0; $hit = 0
        if ($State.msgs) { foreach ($v in $State.msgs.Values) { $miss += $v[0]; $hit += $v[1] } }
        $tokensIn = $miss + $hit
        $tokensOut = [int]($State.outChars / $CharsPerToken) + $State.thinkTokens
        # Нет ни одного usage — цену не пишем: нулём она соврёт про расход у провайдера
        $realCost = $null
        if ($State.usageSeen -and $State.price) { $realCost = ($miss * [double]$State.price.inputMiss + $hit * [double]$State.price.inputHit + $tokensOut * [double]$State.price.output) / 1e6 }
        $costKnown = ($null -ne $realCost)
        $exact = $false; $counter = $null
        $readLoop = ($tokensIn -gt $ReadLoopInputTokens) -and -not $State.wrote
    }
    $seconds = [int]((Get-Date) - $State.started).TotalSeconds
    $line = [ordered]@{
        ts = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz'); provider = $State.provider; tier = $State.tier
        model = $State.model; effort = $State.effort; mode = $State.mode; dir = $State.dir
        tokensIn = $tokensIn; tokensOut = $tokensOut
        costUsd = $(if ($null -eq $realCost) { $null } else { [math]::Round($realCost, 6) }); costKnown = $costKnown; costExact = $exact; capUsd = $State.cap
        claudeCounterUsd = $(if ($null -eq $counter) { $null } else { [math]::Round($counter, 6) })
        seconds = $seconds; verdict = $Verdict; partial = $Partial; readLoop = $readLoop
        ownerApproved = [bool]$State.ownerApproved
    } | ConvertTo-Json -Compress
    try {
        $logDir = Split-Path -Parent $State.logFile
        if ($logDir -and -not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
        [IO.File]::AppendAllText($State.logFile, $line + "`n", (New-Object Text.UTF8Encoding($false)))
    } catch { [Console]::Error.WriteLine("журнал не записан: $($_.Exception.Message)") }
}

function Invoke-Run {
    # Квитанция попытки run: каталог -Dir (или текущий), даже если отказ случится ниже
    $receiptCwd = if ($Dir -and (Test-Path -LiteralPath $Dir -PathType Container)) { (Resolve-Path -LiteralPath $Dir).Path } else { (Resolve-Path -LiteralPath '.').Path }
    Start-Receipt 'run' $receiptCwd $null
    try {
        # Замок ступени: strong — только с разрешением владельца в чате, и отказ раньше любых проверок и запусков
        if ($Tier -eq 'strong' -and -not $OwnerApproved) {
            Stop-Worker 'strong запускается только с разрешения владельца: добавьте --owner-approved, когда владелец разрешил в чате'
        }
        foreach ($pair in @(@('Provider', $Provider), @('Tier', $Tier), @('Mode', $Mode), @('Dir', $Dir), @('Brief', $Brief))) {
            if (-not $pair[1]) { Stop-Worker 'обязательны -Provider -Tier -Mode -Dir -Brief' }
        }
        if (-not (Get-Command $ClaudeBin -ErrorAction SilentlyContinue)) { Stop-Worker "нет команды $ClaudeBin" }
        $prof = Read-Profile (Find-Profile $Provider)
        $tierNode = $prof.tiers.$Tier
        if (-not $tierNode) { Stop-Worker "в профиле нет ступени «$Tier»" }
        $model = $tierNode.model
        $script:ReceiptModel = $model
        $cheapModel = $prof.tiers.cheap.model
        $efforts = @($prof.efforts)
        if (-not $Effort) { $Effort = $prof.defaultEffort }
        if (-not $Effort) { Stop-Worker 'не задан -Effort и нет defaultEffort' }
        if ($efforts -notcontains $Effort) { Stop-Worker "уровень «$Effort» не из списка провайдера: $($efforts -join ',')" }
        if ($Budget) {
            if ($Budget -notmatch '^[0-9]+(\.[0-9]+)?$') { Stop-Worker '-Budget — число в долларах, например 0.30' }
            $cap = [double]::Parse($Budget, [Globalization.CultureInfo]::InvariantCulture)
        } else {
            # Потолок по умолчанию — страховка от зацикливания, maxRunUsd профиля; нет поля — запуск без потолка
            $cap = $null
            if ($null -ne $prof.maxRunUsd) {
                if ("$($prof.maxRunUsd)" -notmatch '^[0-9]+(\.[0-9]+)?$') { Stop-Worker 'maxRunUsd в профиле — число в долларах' }
                $cap = [double]$prof.maxRunUsd
            }
        }
        # Без цен в профиле реальную стоимость не посчитать: потолок не применим
        $price = if ($prof.prices) { $prof.prices.$model } else { $null }
        $capNote = ''
        if (-not $price) { $cap = $null; $capNote = 'потолок не считается: в профиле нет цен' }
        elseif ($null -eq $cap) { $capNote = 'потолок не задан: в профиле нет maxRunUsd' }
        if ($env:BRIGADIER_WORKER_LOG) { $LogFile = $env:BRIGADIER_WORKER_LOG }
        elseif ($prof.logFile) {
            $LogFile = [Environment]::ExpandEnvironmentVariables([string]$prof.logFile)
            if ($LogFile -match '^~[\\/]') { $LogFile = Join-Path $HOME $LogFile.Substring(2) }
        } else { $LogFile = $DefaultLogFile }
        # Каталог worktree: переменная сильнее, затем worktreesDir профиля, затем временный каталог
        # Временный каталог лежит на системном диске, а исполнитель собирает проект внутри своей копии
        if (-not $env:BRIGADIER_WORKER_WORKTREES -and $prof.worktreesDir) {
            $WorktreesRoot = [Environment]::ExpandEnvironmentVariables([string]$prof.worktreesDir)
            if ($WorktreesRoot -match '^~[\\/]') { $WorktreesRoot = Join-Path $HOME $WorktreesRoot.Substring(2) }
        }
        if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { Stop-Worker "нет каталога $Dir" }
        $workDir = (Resolve-Path -LiteralPath $Dir).Path

        # Режим write: основное дерево репозитория не трогаем — worktree создаётся ниже, после проверок ключа и брифа
        $makeWorktree = $false
        if ($Mode -eq 'write' -and -not $AllowMainTree) {
            $gitDir = (& git -C $workDir rev-parse --absolute-git-dir 2>$null)
            if ($LASTEXITCODE -ne 0) { Stop-Worker "режим write: $workDir не в git-репозитории" }
            $commonDir = (& git -C $workDir rev-parse --path-format=absolute --git-common-dir 2>$null)
            if ($gitDir -eq $commonDir) { $makeWorktree = $true; $repoRoot = $workDir }
        }

        $key = Read-Key $prof
        if (-not $key) {
            Write-LegacyKeyHint $prof $Provider
            Stop-Worker "ключ провайдера «$Provider» не найден: worker.ps1 set-key $Provider"
        }

        if ($Mode -eq 'read') { $allowed = $ReadAllowed; $denied = $ReadDenied } else { $allowed = $WriteAllowed; $denied = $WriteDenied }
        foreach ($extra in $BashAllow) { $allowed = "$allowed,Bash($extra)" }

        if ($Brief -eq '-') { $briefText = [Console]::In.ReadToEnd() } else {
            if (-not (Test-Path -LiteralPath $Brief)) { Stop-Worker "нет файла брифа $Brief" }
            $briefText = Get-Content -LiteralPath $Brief -Raw -Encoding UTF8
        }
        $briefFile = [IO.Path]::GetTempFileName()
        [IO.File]::WriteAllText($briefFile, $briefText, (New-Object Text.UTF8Encoding($false)))

        # Первая строка брифа нужна для сообщения коммита: без «Задача (write):», по символам и границе слова
        $briefTitle = ($briefText -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
        if (-not $briefTitle) { $briefTitle = 'задача исполнителя' }
        $briefTitle = $briefTitle.Trim()
        if ($briefTitle.StartsWith('Задача (write):')) { $briefTitle = $briefTitle.Substring(('Задача (write):').Length).Trim() }
        $briefTitle = ($briefTitle -replace '\s+', ' ')
        if ($briefTitle.Length -gt 72) {
            $cut = $briefTitle.Substring(0, 72)
            $space = $cut.LastIndexOf(' ')
            if ($space -gt 0) { $cut = $cut.Substring(0, $space) }
            $briefTitle = $cut.TrimEnd(' ', ',', ';', ':', '—', '-')
        }
        if (-not $briefTitle) { $briefTitle = 'задача исполнителя' }

        # Журнал хода: каталог и имя считаются заранее, штамп тот же, что у ветки worktree
        $LiveRoot = Get-LiveRoot $Provider
        $runStamp = (Get-Date).ToString('yyyyMMdd-HHmmss') + "-$PID"
        $LiveFile = Join-Path $LiveRoot "$runStamp.log"
        try { New-Item -ItemType Directory -Path $LiveRoot -Force | Out-Null } catch { Stop-Worker "не создать каталог журналов $LiveRoot" }
        try { [IO.File]::WriteAllText($LiveFile, '', (New-Object Text.UTF8Encoding($false))) } catch { Stop-Worker "не создать журнал хода $LiveFile" }
        Clear-OldLive $LiveRoot
        [Console]::Error.WriteLine("ход вживую: $LiveFile")

        $wtPath = ''; $wtBranch = ''; $wtBase = ''
        if ($makeWorktree) {
            # База worktree: -Base, по умолчанию HEAD — основное дерево может стоять на чужой ветке
            $baseRef = if ($Base) { $Base } else { 'HEAD' }
            $null = & git -C $workDir rev-parse --verify --quiet "$baseRef^{commit}" 2>$null
            if ($LASTEXITCODE -ne 0) { Stop-Worker "в репозитории $workDir нет ref «$baseRef»: worktree не от чего создавать" }
            $wtBase = (& git -C $workDir rev-parse --short "$baseRef^{commit}" 2>$null)
            if ($LASTEXITCODE -ne 0) { Stop-Worker "в репозитории $workDir нет коммитов: нечего брать за основу worktree" }
            # Штамп с суффиксом процесса общий с журналом хода: исполнители в одну секунду не совпадают именами
            $wtBranch = "$BranchPrefix/$runStamp"
            New-Item -ItemType Directory -Path $WorktreesRoot -Force | Out-Null
            $wtPath = Join-Path $WorktreesRoot ('wt.' + [Guid]::NewGuid().ToString('N').Substring(0, 6))
            & git -C $workDir worktree add -q -b $wtBranch $wtPath $baseRef 2>&1 | ForEach-Object { [Console]::Error.WriteLine($_) }
            if ($LASTEXITCODE -ne 0) { Stop-Worker 'git worktree add не удался' }
            $workDir = $wtPath
        }

        # Аргументы проверены, worktree создан: модель стартует ниже, поэтому событие идёт до старта
        # Id запуска — время и pid, тот же штамп, что у журнала хода и ветки worktree
        $runId = $runStamp
        $script:RunId = $runId
        Write-BrigadierEvent @('run-started', '--run-id', $runId, '--mode', $Mode, '--model', $model, '--effort', $Effort)
        $script:EventActive = 'run'

        # Подмена сервера живёт только в этом процессе и его детях, затем возвращается как было
        $names = @('CLAUDE_CODE_OAUTH_TOKEN', 'ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_BASE_URL', 'ANTHROPIC_MODEL',
            'ANTHROPIC_DEFAULT_OPUS_MODEL', 'ANTHROPIC_DEFAULT_SONNET_MODEL', 'ANTHROPIC_DEFAULT_HAIKU_MODEL',
            'CLAUDE_CODE_SUBAGENT_MODEL', 'CLAUDE_CODE_EFFORT_LEVEL', 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC', 'BRIGADIER_WORKER',
            'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX', 'CLAUDE_CODE_USE_FOUNDRY')
        $extraEnv = @{}
        if ($prof.extraEnv) { foreach ($p in $prof.extraEnv.PSObject.Properties) { $extraEnv[$p.Name] = [string]$p.Value; $names += $p.Name } }
        $saved = @{}
        foreach ($n in $names) { $saved[$n] = [Environment]::GetEnvironmentVariable($n, 'Process') }

        $errFile = [IO.Path]::GetTempFileName()
        $started = Get-Date
        $state = @{
            logFile = $LogFile; provider = $Provider; tier = $Tier; model = $model; effort = $Effort; mode = $Mode
            dir = $workDir; price = $price; cap = $cap; ownerApproved = [bool]$OwnerApproved; started = $started
            msgs = @{}; outChars = 0; thinkTokens = 0; wrote = $false; usageSeen = $false; proc = $null
        }
        $script:RunState = $state
        # Снятие с клавиатуры: выход делаем сами, чтобы журнал успел получить строку с verdict «снят»
        # Повторный Ctrl+C вторую строку не добавляет — Write-RunLog смотрит на script:JournalWritten
        $interruptHandler = [ConsoleCancelEventHandler]{
            param($sender, $e)
            $e.Cancel = $true
            try {
                $st = $script:RunState
                if ($st) {
                    if ($st.proc -and -not $st.proc.HasExited) { & taskkill /T /F /PID $st.proc.Id 2>&1 | Out-Null }
                    Write-RunLog -State $st -Verdict 'снят' -Partial $true
                }
                if ($script:RunId -and $script:EventActive -eq 'run') {
                    $script:EventActive = ''
                    Write-BrigadierEvent @('run-failed', '--run-id', $script:RunId, '--reason', 'снят')
                }
            } finally {
                # Environment.Exit не выполняет finally функций: квитанцию пишем здесь
                $script:ReceiptVerdict = 'failed'
                $script:ReceiptReason = 'снят'
                Write-PendingReceipt
                # Выход обязателен: иначе отменённый Ctrl+C оставит запуск работать
                [Environment]::Exit(130)
            }
        }
        try { [Console]::add_CancelKeyPress($interruptHandler) } catch {
            # Без консоли (перенаправленный ввод, служба) Ctrl+C не приходит — обычный путь не меняется
        }
        try {
            foreach ($n in @('CLAUDE_CODE_OAUTH_TOKEN', 'ANTHROPIC_API_KEY', 'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX', 'CLAUDE_CODE_USE_FOUNDRY')) {
                [Environment]::SetEnvironmentVariable($n, $null, 'Process')
            }
            $env:ANTHROPIC_BASE_URL = $prof.baseUrl
            $env:ANTHROPIC_AUTH_TOKEN = $key
            $env:ANTHROPIC_MODEL = $model
            $env:ANTHROPIC_DEFAULT_OPUS_MODEL = $model
            $env:ANTHROPIC_DEFAULT_SONNET_MODEL = $model
            $env:ANTHROPIC_DEFAULT_HAIKU_MODEL = $cheapModel
            $env:CLAUDE_CODE_SUBAGENT_MODEL = $model
            $env:CLAUDE_CODE_EFFORT_LEVEL = $Effort
            $env:CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = '1'
            $env:BRIGADIER_WORKER = '1'
            foreach ($k in $extraEnv.Keys) { [Environment]::SetEnvironmentVariable($k, $extraEnv[$k], 'Process') }

            $claudeArgs = @('-p', '--bare', '--no-session-persistence', '--output-format', 'stream-json', '--verbose',
                '--model', $model, '--permission-mode', 'dontAsk',
                '--allowedTools', $allowed, '--disallowedTools', $denied, '--append-system-prompt', $WorkerPrompt)
            # Аргументы собираются одной строкой: элементы с пробелами берём в кавычки сами (двойных кавычек внутри аргументов нет)
            $argLine = ($claudeArgs | ForEach-Object { '"' + $_ + '"' }) -join ' '
            $claudeExe = (Get-Command $ClaudeBin).Source
            Push-Location $workDir
            # Модель сейчас стартует: ошибки после этой точки — уже не «до старта модели»
            try {
                $run = Invoke-ClaudeStream $claudeExe $argLine $briefFile $price $cap $errFile $state $LiveFile
            } finally { Pop-Location }
        } finally {
            foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, $saved[$n], 'Process') }
            Remove-Item -LiteralPath $briefFile -Force -ErrorAction SilentlyContinue
        }

        $err = (Get-Content -LiteralPath $errFile -Raw -Encoding UTF8)
        Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue

        $result = [string]$run.result; $verdict = $run.verdict; $partial = $run.partial
        $realCost = $run.costUsd; $noUsage = [bool]$run.noUsage; $counter = $run.counter; $exact = $run.exact; $readLoop = [bool]$run.readLoop
        $tokensIn = $run.tokMiss + $run.tokHit; $tokensOut = $run.tokOut
        if (-not $result -and $verdict -eq 'упёрся в бюджет') { $result = '(обрыв по потолку до первого текстового ответа исполнителя)' }
        elseif (-not $result -and $verdict -eq 'нет счёта токенов') { $result = '(обрыв: в потоке не было счёта токенов, провайдер мог списать деньги)' }
        elseif ($verdict -ne 'успех' -and -not $result) {
            $tail = if ($err) { $err.Substring(0, [Math]::Min(500, $err.Length)) } else { 'пусто' }
            $result = "(пустой ответ; stderr: $tail)"
        } elseif ($partial -and $result) { $result = "[частичный результат: последний ответ исполнителя до обрыва]`n" + $result }
        $seconds = [int]((Get-Date) - $started).TotalSeconds

        # Строка журнала без текста брифа; снятие сюда не доходит — его пишет обработчик Ctrl+C
        Write-RunLog -State $state -Verdict $verdict -Partial $partial -Run $run

        # Итог запуска в движке: успех — run-finished со стоимостью, иначе run-failed с причиной
        $script:EventActive = ''
        if ($verdict -eq 'успех') {
            $eventArgs = @('run-finished', '--run-id', $runId, '--model', $model, '--effort', $Effort)
            if ($null -ne $realCost) {
                $eventArgs += @('--cost', [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0}', [double]$realCost))
            }
            Write-BrigadierEvent $eventArgs
        } else {
            Write-BrigadierEvent @('run-failed', '--run-id', $runId, '--reason', $verdict)
        }

        Write-Output $result
        Write-Output '---'
        Write-Output "исполнитель: провайдер=$Provider ступень=$Tier модель=$model уровень=$Effort режим=$Mode"
        # Чужая модель: claude не знает её и может не присылать usage, тогда счёт по потоку не сходится с кабинетом провайдера
        if ($err -match 'unrecognized_model') {
            Write-Output "внимание: claude не знает модель $model (stderr: unrecognized_model) — счёта токенов по потоку может не быть"
        }
        Write-Output ("токены: вход={0} выход={1}; время: {2}с" -f $tokensIn, $tokensOut, $seconds)
        if ($readLoop) {
            Write-Output ("внимание: вход {0} токенов перевалил порог {1} без единого вызова записи — признак чтения по кругу" -f $tokensIn, $ReadLoopInputTokens)
        }
        if ($noUsage) {
            Write-Output 'стоимость: неизвестна — провайдер мог списать деньги, сверить по его кабинету'
        } else {
            $costText = if ($null -eq $realCost) { 'неизвестна (нет prices в профиле)' }
            elseif ($exact) { ('${0:N4}' -f $realCost) }
            else { ('~${0:N4} (оценка: выход по длине текста, итога от claude нет)' -f $realCost) }
            $counterText = if ($null -eq $counter) { 'нет итогового события' } else { ('${0:N4}' -f $counter) }
            Write-Output ("стоимость: {0}; счётчик claude (справочно, по ценам Claude): {1}" -f $costText, $counterText)
        }
        if ($null -ne $cap) { Write-Output ('потолок: ${0:N4} (в настоящих долларах провайдера)' -f $cap) }
        elseif ($capNote) { Write-Output $capNote }
        if ($partial) { Write-Output 'результат частичный' }
        Write-Output "итог: $verdict"
        Write-Output "журнал хода: $LiveFile"
        if ($wtPath) { Write-WorktreeResult $wtPath $wtBranch $wtBase $briefTitle $repoRoot }
        if ($verdict -eq 'успех') { $script:ReceiptVerdict = 'ok' } else { $script:ReceiptReason = $verdict }
        switch ($verdict) { 'успех' { exit 0 } 'упёрся в бюджет' { exit 2 } default { exit 1 } }
    } catch {
        if (-not $script:ReceiptReason) { $script:ReceiptReason = $_.Exception.Message }
        throw
    } finally {
        Write-PendingReceipt
    }
}

# Показ журнала хода вживую: путь или самый свежий в каталоге журналов
# Конец — строка итога, тогда ожидание чтения больше не нужно и команда выходит с кодом 0
function Invoke-Watch([string] $Path) {
    $LiveRoot = Get-LiveRoot 'deepseek'
    if (-not $Path) {
        $latest = Get-ChildItem -LiteralPath $LiveRoot -Filter '*.log' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $latest) { Stop-Worker "нет журналов хода в $LiveRoot — сначала запустите worker.ps1 run" }
        $Path = $latest.FullName
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { Stop-Worker "нет журнала хода $Path" }
    Get-Content -LiteralPath $Path -Wait -Encoding UTF8 | ForEach-Object {
        Write-Output $_
        if ($_ -match '■ итог:') { break }
    }
    exit 0
}

switch ($Command) {
    'set-key' { Invoke-SetKey $(if ($Provider) { $Provider } else { $ProviderPos }) }
    'import-key' { Invoke-ImportKey $(if ($Provider) { $Provider } else { $ProviderPos }) }
    'check' { Invoke-Check $(if ($Provider) { $Provider } else { $ProviderPos }) }
    'watch' { Invoke-Watch $ProviderPos }
    'run' { Invoke-Run }
    default { Get-Content -LiteralPath $MyInvocation.MyCommand.Path -TotalCount 16 | ForEach-Object { $_ -replace '^# ?', '' } | Write-Error; exit 1 }
}
