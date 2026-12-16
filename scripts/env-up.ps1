# Wlacza srodowisko: RDS, cache i endpoint, potem EC2, na koncu reszta (ALB, WAF, CloudFront).
$ErrorActionPreference = "Continue"
$infra = Join-Path $PSScriptRoot "..\iac-infrastructure"

# 1. Uruchomienie RDS (bez czekania na dostepnosc)
aws rds start-db-instance --db-instance-identifier bsiaw-db | Out-Null
Write-Host "RDS: uruchamianie"

# 2. Najpierw to, czego aplikacja potrzebuje przy starcie: cache, app.env, endpoint Secrets Managera
Push-Location $infra
terraform apply -auto-approve "-target=aws_s3_object.app_config" "-target=module.secrets"
$code = $LASTEXITCODE
Pop-Location
if ($code -ne 0) {
    Write-Host "BLAD: Terraform (etap 1) nie powiodl sie. EC2 nie zostaly uruchomione."
    Read-Host "Nacisnij Enter, aby zamknac"
    exit 1
}

# 3. Uruchomienie zatrzymanych instancji EC2 (ALB przyjmuje tylko dzialajace instancje)
$ids = aws ec2 describe-instances --filters "Name=tag:Project,Values=bsiaw" "Name=instance-state-name,Values=stopped" --query "Reservations[].Instances[].InstanceId" --output text

if ($ids -and $ids -ne "None") {
    aws ec2 start-instances --instance-ids $ids.Split() | Out-Null
    Write-Host "EC2: uruchamianie $ids"
    aws ec2 wait instance-running --instance-ids $ids.Split()
}

# 4. Reszta infrastruktury: ALB, WAF, CloudFront, podpiecie EC2 do ALB
Push-Location $infra
terraform apply -auto-approve
$code = $LASTEXITCODE
Pop-Location
if ($code -ne 0) {
    Write-Host "BLAD: Terraform (etap 2) nie powiodl sie. Uruchom skrypt ponownie."
    Read-Host "Nacisnij Enter, aby zamknac"
    exit 1
}

# 5. Oczekiwanie na dwa zdrowe cele w Target Group (maksymalnie ok. 10 minut)
Write-Host "Oczekiwania na dwa zdrowe cele w Target Group (maksymalnie ok. 10 minut)"
$tg = aws elbv2 describe-target-groups --names bsiaw-app --query "TargetGroups[0].TargetGroupArn" --output text

if ($tg -and $tg -ne "None") {
    for ($i = 0; $i -lt 30; $i++) {
        $states = (aws elbv2 describe-target-health --target-group-arn $tg --query "TargetHealthDescriptions[].TargetHealth.State" --output text) -split "\s+"

        if ($states.Count -ge 2 -and -not ($states | Where-Object { $_ -ne "healthy" })) { break }

        Start-Sleep -Seconds 20
    }
    Write-Host "Cele w Target Group: $states"
}
else {
    Write-Host "Brak Target Group bsiaw-app (ALB nie istnieje) - pomijam oczekiwanie."
}

Write-Host "Srodowisko: https://app.securewebapp.click"
Read-Host "Nacisnij Enter, aby zamknac"