# Testy z komputera (rozdz. 17): dostep, TLS, naglowki, cache CDN i segmentacja sieci.
# Tylko odczyt - skrypt niczego nie zmienia w AWS.
$ErrorActionPreference = "Continue"
$app = "app.securewebapp.click"
$results = @()

function Add-Result($Id, $Name, $Ok, $Details) {
    $script:results += [pscustomobject]@{ ID = $Id; Test = $Name; Wynik = $(if ($Ok) { "PASS" } else { "FAIL" }); Szczegoly = $Details }
}
function Get-HttpCode($Url) { curl.exe -s -m 8 -o NUL -w "%{http_code}" $Url }

# Bez dzialajacego AWS CLI puste odpowiedzi wygladalyby jak brak problemow
aws sts get-caller-identity --query Account --output text | Out-Null
if ($LASTEXITCODE -ne 0) { Write-Host "BLAD: brak sesji AWS. Wykonaj: aws login"; exit 1 }

# D1 - dostep do aplikacji
$code = Get-HttpCode "https://$app/health/"
Add-Result "D1" "HTTPS przez CloudFront" ($code -eq "200") "kod $code"
$code = Get-HttpCode "http://$app/health/"
Add-Result "D1" "HTTP odrzucone" ($code -eq "403") "kod $code"
$alb = aws elbv2 describe-load-balancers --names bsiaw-alb --query "LoadBalancers[0].DNSName" --output text
if ($alb) {
    $code = curl.exe -s -k -m 8 -o NUL -w "%{http_code}" "https://$alb/health/"
    $curlExit = $LASTEXITCODE
    Add-Result "D1" "ALB z pominieciem CloudFront" ($curlExit -eq 28) $(if ($curlExit -eq 28) { "brak odpowiedzi (timeout)" } else { "kod $code, curl $curlExit" })
}
else { Add-Result "D1" "ALB z pominieciem CloudFront" $false "nie znaleziono ALB" }

# D2 - wersje TLS (openssl z Gita, bo Windows sam blokuje stare wersje)
$ssl = "C:\Program Files\Git\usr\bin\openssl.exe"
if (-not (Test-Path $ssl)) { $ssl = "C:\Program Files\Git\mingw64\bin\openssl.exe" }
if (Test-Path $ssl) {
    foreach ($v in "tls1_1", "tls1_2", "tls1_3") {
        $name = $v.Replace("tls1_", "TLS 1.")
        # Ponowienie tylko wtedy, gdy serwer w ogole nie odpowiedzial (np. chwilowy blad sieci lub DNS)
        for ($try = 1; $try -le 3; $try++) {
            $out = ("Q" | & $ssl s_client -connect "${app}:443" -servername $app "-$v" -cipher "ALL:@SECLEVEL=0" 2>&1 | ForEach-Object { "$_" }) -join "`n"
            $rejected = $out -match "alert protocol version|alert number 70"
            $cipher = if ($out -match "New, TLSv1\.\d, Cipher is ([^\s(]+)") { $Matches[1] } else { $null }
            if ($rejected -or $cipher) { break }
            Start-Sleep -Seconds 2
        }
        $details = if ($rejected) { "serwer: protocol version" } elseif ($cipher) { "polaczono: $cipher" } else {
            $err = ($out -split "`n" | Where-Object { $_ -match "error|errno|failed" } | Select-Object -First 1)
            "brak odpowiedzi: $err"
        }
        if ($v -eq "tls1_1") { Add-Result "D2" "$name odrzucony" $rejected $details }
        else { Add-Result "D2" "$name dziala" ([bool]$cipher) $details }
    }
}
else { Add-Result "D2" "Wersje TLS" $false "brak openssl (zainstaluj Git for Windows)" }

# D3 - naglowki, ciasteczka i cache plikow statycznych
$headers = curl.exe -s -m 8 -o NUL -D - "https://$app/login/"
foreach ($h in "Strict-Transport-Security", "Content-Security-Policy", "X-Frame-Options", "X-Content-Type-Options") {
    $line = $headers | Where-Object { $_ -match "^${h}:" } | Select-Object -First 1
    $value = if ($line) { ($line -split ":", 2)[1].Trim() } else { "brak" }
    if ($value.Length -gt 40) { $value = $value.Substring(0, 40) + "..." }
    Add-Result "D3" $h ([bool]$line) $value
}
$cookies = @($headers | Where-Object { $_ -match "^Set-Cookie:" })
$insecure = @($cookies | Where-Object { $_ -notmatch ";\s*Secure" })
Add-Result "D3" "Ciasteczka z flaga Secure" ($cookies.Count -gt 0 -and $insecure.Count -eq 0) "ciasteczek: $($cookies.Count), bez Secure: $($insecure.Count)"

$page = curl.exe -s -m 8 "https://$app/admin/login/" | Out-String
if ($page -match 'href="(/static/[^"]+\.css)"') {
    $css = "https://$app" + $Matches[1]
    Get-HttpCode $css | Out-Null
    Start-Sleep -Seconds 1
    $cache = (curl.exe -s -m 8 -o NUL -D - $css | Where-Object { $_ -match "^X-Cache:" }) -replace "^X-Cache:\s*", ""
    Add-Result "D3" "Cache plikow /static/" ($cache -match "^Hit") "$cache"
}
else { Add-Result "D3" "Cache plikow /static/" $false "nie znaleziono pliku CSS" }

# A1 - forum bez logowania
$redirect = curl.exe -s -m 8 -o NUL -w "%{http_code} %{redirect_url}" "https://$app/forum/"
Add-Result "A1" "Forum bez logowania" ($redirect -match "^302 .*/login/") ($redirect -replace "https://$app", "")

# S1 - segmentacja sieci
function Test-Closed($Id, $Name, $Target, $Port) {
    if (-not $Target -or $Target -eq "None") { Add-Result $Id $Name $false "nie znaleziono zasobu"; return }
    $ip = try { [System.Net.Dns]::GetHostAddresses($Target)[0].IPAddressToString } catch { "brak DNS" }
    $tcp = New-Object System.Net.Sockets.TcpClient
    $open = try { $tcp.ConnectAsync($Target, $Port).Wait(4000) -and $tcp.Connected } catch { $false }
    $tcp.Dispose()
    $private = $ip -match "^10\." -or $ip -eq "brak DNS"
    Add-Result $Id $Name (-not $open -and $private) "$ip, port $Port $(if ($open) { 'OTWARTY' } else { 'niedostepny' })"
}
$db = aws rds describe-db-instances --db-instance-identifier bsiaw-db --query "DBInstances[0].Endpoint.Address" --output text
Test-Closed "S1" "RDS z Internetu" $db 5432
$cacheHost = aws elasticache describe-replication-groups --replication-group-id bsiaw-cache --query "ReplicationGroups[0].NodeGroups[0].PrimaryEndpoint.Address" --output text
Test-Closed "S1" "Valkey z Internetu" $cacheHost 6379

$ec2 = aws ec2 describe-instances --filters "Name=tag:Project,Values=bsiaw" "Name=instance-state-name,Values=running" --query "Reservations[].Instances[].[InstanceId,PublicIpAddress]" --output json | ConvertFrom-Json
$public = @($ec2 | Where-Object { $_[1] })
Add-Result "S1" "EC2 bez publicznych adresow" (@($ec2).Count -gt 0 -and $public.Count -eq 0) "instancji: $(@($ec2).Count), z publicznym IP: $($public.Count)"

$vpc = aws ec2 describe-vpcs --filters "Name=tag:Project,Values=bsiaw" --query "Vpcs[0].VpcId" --output text
if ($vpc -and $vpc -ne "None") {
    $open4 = aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc" "Name=ip-permission.cidr,Values=0.0.0.0/0" --query "SecurityGroups[].GroupName" --output text
    $ok4 = $LASTEXITCODE -eq 0
    $open6 = aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$vpc" "Name=ip-permission.ipv6-cidr,Values=::/0" --query "SecurityGroups[].GroupName" --output text
    $ok6 = $LASTEXITCODE -eq 0
    Add-Result "S1" "Reguly wejsciowe 0.0.0.0/0" ($ok4 -and $ok6 -and -not $open4 -and -not $open6) $(if ("$open4$open6") { "$open4 $open6" } else { "brak" })
}
else { Add-Result "S1" "Reguly wejsciowe 0.0.0.0/0" $false "nie znaleziono VPC" }

$results | Format-Table -AutoSize
$failed = @($results | Where-Object { $_.Wynik -eq "FAIL" }).Count
Write-Host "Testy: $($results.Count), nieudane: $failed"
