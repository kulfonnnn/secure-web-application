# Test kopii zapasowych (rozdz. 17): DR (snapshot) i PITR (chwila t0) w jednym przebiegu.
# UWAGA: tworzy dwie platne, tymczasowe bazy i snapshot. Usuwa je na koncu, po nacisnieciu Enter.
#   .\scripts\verify-backup.ps1            - pelny test
#   .\scripts\verify-backup.ps1 -Cleanup   - tylko sprzatanie po przerwanym tescie
param([switch]$Cleanup)
$ErrorActionPreference = "Stop"
$source = "bsiaw-db"
$drDb = "bsiaw-db-dr-restore"
$pitrDb = "bsiaw-db-pitr-restore"
$snapshot = "bsiaw-db-verify"

function Invoke-Aws {
    $out = aws @args
    if ($LASTEXITCODE -ne 0) { throw "Polecenie nie powiodlo sie: aws $($args[0..1] -join ' ')" }
    $out
}
function Get-TestDatabases {
    (Invoke-Aws rds describe-db-instances --query "DBInstances[].DBInstanceIdentifier" --output text) -split "\s+" |
        Where-Object { $_ -in $drDb, $pitrDb }
}
function Get-TestSnapshot {
    (Invoke-Aws rds describe-db-snapshots --snapshot-type manual --query "DBSnapshots[].DBSnapshotIdentifier" --output text) -split "\s+" |
        Where-Object { $_ -eq $snapshot }
}
function Remove-TestResources {
    foreach ($db in Get-TestDatabases) {
        aws rds delete-db-instance --db-instance-identifier $db --skip-final-snapshot --delete-automated-backups --query "DBInstance.DBInstanceStatus" --output text
        if ($LASTEXITCODE -eq 0) { Write-Host "Usuwanie bazy: $db" } else { Write-Host "BLAD: nie usunieto $db. Uruchom pozniej skrypt z -Cleanup." }
    }
    if (Get-TestSnapshot) {
        aws rds delete-db-snapshot --db-snapshot-identifier $snapshot --query "DBSnapshot.Status" --output text
        if ($LASTEXITCODE -eq 0) { Write-Host "Usuwanie snapshotu: $snapshot" } else { Write-Host "BLAD: nie usunieto $snapshot. Uruchom pozniej skrypt z -Cleanup." }
    }
}

if ($Cleanup) { Remove-TestResources; return }
if ((Get-TestDatabases) -or (Get-TestSnapshot)) { throw "Zostaly zasoby z poprzedniego testu. Uruchom najpierw: .\scripts\verify-backup.ps1 -Cleanup" }

$db = Invoke-Aws rds describe-db-instances --db-instance-identifier $source --query "DBInstances[0]" --output json | Out-String | ConvertFrom-Json
if ($db.DBInstanceStatus -ne "available") { throw "Baza $source nie dziala (stan: $($db.DBInstanceStatus))." }

# Przywrocone bazy dostaja te sama siec, grupe bezpieczenstwa i parametry (TLS) co oryginal
$config = @(
    "--db-instance-class", $db.DBInstanceClass,
    "--db-subnet-group-name", $db.DBSubnetGroup.DBSubnetGroupName,
    "--db-parameter-group-name", $db.DBParameterGroups[0].DBParameterGroupName,
    "--vpc-security-group-ids", $db.VpcSecurityGroups[0].VpcSecurityGroupId,
    "--no-multi-az", "--no-publicly-accessible",
    "--query", "DBInstance.DBInstanceStatus", "--output", "text"
)

# 1. Chwila t0, potem zmiana danych (znacznik)
$t0 = [DateTime]::UtcNow
$t0Text = $t0.ToString("yyyy-MM-ddTHH:mm:ssZ")
Write-Host "t0 (UTC): $t0Text"
Write-Host "Zarejestruj teraz w aplikacji uzytkownika: pitr-marker"
Read-Host "Po rejestracji nacisnij Enter i nie zmieniaj juz danych w aplikacji"

try {
    # 2. Snapshot zawiera znacznik, wiec ma byc identyczny z oryginalem
    Write-Host "Tworzenie snapshotu..."
    Invoke-Aws rds create-db-snapshot --db-instance-identifier $source --db-snapshot-identifier $snapshot --query "DBSnapshot.Status" --output text | Out-Null
    Invoke-Aws rds wait db-snapshot-available --db-snapshot-identifier $snapshot

    $started = @{}
    $finished = @{}
    Invoke-Aws rds restore-db-instance-from-db-snapshot --db-instance-identifier $drDb --db-snapshot-identifier $snapshot @config | Out-Null
    $started[$drDb] = Get-Date
    Write-Host "DR: rozpoczeto przywracanie snapshotu"

    # 3. PITR jest mozliwy dopiero, gdy AWS zapisze logi transakcji pozniejsze niz t0 (zwykle do ok. 5 minut)
    Write-Host "PITR: oczekiwanie, az t0 bedzie dostepne do przywrocenia..."
    $available = $false
    for ($i = 0; $i -lt 40; $i++) {
        $latest = Invoke-Aws rds describe-db-instances --db-instance-identifier $source --query "DBInstances[0].LatestRestorableTime" --output text
        if ([DateTimeOffset]::Parse($latest, [Globalization.CultureInfo]::InvariantCulture).UtcDateTime -gt $t0) { $available = $true; break }
        Start-Sleep -Seconds 30
    }
    if (-not $available) { throw "t0 nie jest dostepne do przywrocenia po 20 minutach." }
    Invoke-Aws rds restore-db-instance-to-point-in-time --source-db-instance-identifier $source --target-db-instance-identifier $pitrDb --restore-time $t0Text @config | Out-Null
    $started[$pitrDb] = Get-Date
    Write-Host "PITR: rozpoczeto przywracanie do $t0Text"

    # 4. Pomiar czasu obu przywrocen (limit 60 minut)
    $limit = (Get-Date).AddMinutes(60)
    while ($finished.Count -lt 2) {
        if ((Get-Date) -gt $limit) { throw "Przywracanie trwa ponad 60 minut." }
        Start-Sleep -Seconds 15
        foreach ($name in $drDb, $pitrDb) {
            if ($finished.ContainsKey($name)) { continue }
            $status = Invoke-Aws rds describe-db-instances --db-instance-identifier $name --query "DBInstances[0].DBInstanceStatus" --output text
            if ($status -eq "available") {
                $finished[$name] = (Get-Date) - $started[$name]
                Write-Host ("{0}: available po {1:hh\:mm\:ss}" -f $name, $finished[$name])
            }
        }
    }

    $drHost = Invoke-Aws rds describe-db-instances --db-instance-identifier $drDb --query "DBInstances[0].Endpoint.Address" --output text
    $pitrHost = Invoke-Aws rds describe-db-instances --db-instance-identifier $pitrDb --query "DBInstances[0].Endpoint.Address" --output text

    Write-Host ""
    Write-Host "t0: $t0Text"
    Write-Host ("Czas odtworzenia DR:   {0:hh\:mm\:ss}" -f $finished[$drDb])
    Write-Host ("Czas odtworzenia PITR: {0:hh\:mm\:ss}" -f $finished[$pitrDb])
    Write-Host ""
    Write-Host "Wklej na instancji EC2:"
    Write-Host "sudo bash /tmp/verify-instance.sh backup $drHost $pitrHost"
    Write-Host ""
    Read-Host "Po zapisaniu zrzutu z instancji nacisnij Enter, aby USUNAC bazy testowe i snapshot"
}
finally {
    Remove-TestResources
}
Write-Host "Kontrola za kilka minut (ma zostac tylko $source):"
Write-Host 'aws rds describe-db-instances --query "DBInstances[].DBInstanceIdentifier" --output text'
