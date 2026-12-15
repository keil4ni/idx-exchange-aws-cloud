# verify.ps1 - health check for the PropertyLite capstone
# run from week-12 folder using .\verify.ps1
# read-only: it creates and changes nothing

$env:AWS_PAGER = ""
$City = "Sacramento"   # a city that exists in your loaded data
$pass = 0
$fail = 0

function Check {
    param([string]$Name, [bool]$Ok, [string]$Detail = "")
    if ($Ok) { Write-Host "[PASS] $Name $Detail" -ForegroundColor Green; $script:pass++ }
    else     { Write-Host "[FAIL] $Name $Detail" -ForegroundColor Red;   $script:fail++ }
}

function Get-StatusCode {
    param([string]$Url)
    try { return (Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 15).StatusCode }
    catch {
        if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode }
        return 0
    }
}

$alb = terraform output -raw alb_dns_name

# ---------------------------------------------------------------- Compute
Write-Host "`n== Compute (ECS Fargate + ALB) ==" -ForegroundColor Cyan

$svc = aws ecs describe-services --cluster training-cluster --services property-api-service --query "services[0]" --output json | ConvertFrom-Json
Check "ECS service has 2 running / 2 desired tasks" (($svc.runningCount -eq 2) -and ($svc.desiredCount -eq 2)) "(running=$($svc.runningCount), desired=$($svc.desiredCount))"
Check "Tasks have no public IP" ($svc.networkConfiguration.awsvpcConfiguration.assignPublicIp -eq "DISABLED")

$taskArns = aws ecs list-tasks --cluster training-cluster --service-name property-api-service --query "taskArns" --output json | ConvertFrom-Json
if (@($taskArns).Count -gt 0) {
    $azs = aws ecs describe-tasks --cluster training-cluster --tasks $taskArns --query "tasks[].availabilityZone" --output json | ConvertFrom-Json | Sort-Object -Unique
    Check "Tasks spread across 2 AZs" (@($azs).Count -ge 2) "($(@($azs) -join ', '))"
} else {
    Check "Tasks spread across 2 AZs" $false "(no running tasks)"
}

$scheme = aws elbv2 describe-load-balancers --names property-api-alb --query "LoadBalancers[0].Scheme" --output text
Check "ALB is internet-facing" ($scheme -eq "internet-facing")

$tg = aws elbv2 describe-target-groups --names property-api-tg --query "TargetGroups[0].TargetGroupArn" --output text
$states = aws elbv2 describe-target-health --target-group-arn $tg --query "TargetHealthDescriptions[].TargetHealth.State" --output json | ConvertFrom-Json
$healthy = @($states | Where-Object { $_ -eq "healthy" }).Count
Check "ALB sees 2 healthy targets" ($healthy -ge 2) "($healthy healthy of $(@($states).Count))"

try {
    $h = Invoke-RestMethod "http://$alb/health" -TimeoutSec 10
    Check "/health through the ALB returns ok" ($h.status -eq "ok") "(version $($h.version))"
} catch {
    Check "/health through the ALB returns ok" $false "($($_.Exception.Message))"
}

# ---------------------------------------------------------------- Data
Write-Host "`n== Data (RDS) ==" -ForegroundColor Cyan

$db = aws rds describe-db-instances --db-instance-identifier property-api-db --query "DBInstances[0]" --output json | ConvertFrom-Json
Check "RDS instance is available" ($db.DBInstanceStatus -eq "available") "($($db.DBInstanceStatus))"
Check "RDS is not publicly accessible" (-not $db.PubliclyAccessible)
Check "RDS storage is encrypted" ([bool]$db.StorageEncrypted)

try {
    $byCity = Invoke-RestMethod "http://$alb/properties?city=$City" -TimeoutSec 15
    $n = @($byCity).Count
    Check "/properties?city=$City returns rows from RDS" ($n -gt 0) "($n rows)"
    if ($n -gt 0) {
        $id = @($byCity)[0].L_ListingID
        $one = Invoke-RestMethod "http://$alb/properties/$id" -TimeoutSec 15
        Check "/properties/<id> single-row lookup works" ($one.L_ListingID -eq $id) "($id)"
    }
    $all = Invoke-RestMethod "http://$alb/properties" -TimeoutSec 15
    Check "More rows than the 3-row sample CSV (not reading the CSV)" (@($all).Count -gt 3) "($(@($all).Count) rows)"
} catch {
    Check "/properties returns rows from RDS" $false "(503 usually means data not loaded yet; check the /ecs/property-api logs)"
}
Check "Unknown listing ID returns 404" ((Get-StatusCode "http://$alb/properties/DOES_NOT_EXIST") -eq 404)

# ---------------------------------------------------------------- Depth item 73
Write-Host "`n== Depth item 73: Secrets Management ==" -ForegroundColor Cyan

$secretArn = $db.MasterUserSecret.SecretArn
Check "RDS master password is managed in Secrets Manager" ($db.MasterUserSecret.SecretStatus -eq "active")

$td = aws ecs describe-task-definition --task-definition property-api --query "taskDefinition.containerDefinitions[0]" --output json | ConvertFrom-Json
$envNames = @($td.environment | ForEach-Object { $_.name })
Check "Password is NOT in the task definition's plain environment" (-not ($envNames -contains "DB_PASSWORD")) "(env vars: $($envNames -join ', '))"

$pwSecret = @($td.secrets) | Where-Object { $_.name -eq "DB_PASSWORD" }
Check "DB_PASSWORD is injected from the Secrets Manager secret" ([bool]$pwSecret -and $pwSecret.valueFrom -like "$secretArn*")

$pol = aws iam get-role-policy --role-name ecs-task-execution-role --policy-name read-db-secret --query PolicyDocument --output json | ConvertFrom-Json
$res = @($pol.Statement.Resource)
Check "Execution role can read only that one secret" (($res.Count -eq 1) -and ($res[0] -eq $secretArn))

$literal = Select-String -Path *.tf -Pattern 'password\s*=\s*"'
Check "No hardcoded password literal in the .tf files" (-not $literal)

# ---------------------------------------------------------------- Depth item 74
Write-Host "`n== Depth item 74: Backup and Restore ==" -ForegroundColor Cyan

Check "Automated backups are on" ($db.BackupRetentionPeriod -ge 1) "(retention = $($db.BackupRetentionPeriod) day(s))"
Check "Point-in-time restore is available" ($null -ne $db.LatestRestorableTime) "(latest: $($db.LatestRestorableTime); can take ~5 min after creation)"
Check "RDS is single-AZ, as documented (accepted risk)" (-not $db.MultiAZ)

Write-Host "Manual snapshots (informational):" -ForegroundColor Gray
aws rds describe-db-snapshots --db-instance-identifier property-api-db --snapshot-type manual --query "DBSnapshots[].[DBSnapshotIdentifier,Status,SnapshotCreateTime]" --output table

# ---------------------------------------------------------------- Observability
Write-Host "`n== Observability ==" -ForegroundColor Cyan

$dash = aws cloudwatch get-dashboard --dashboard-name training-dashboard --query DashboardName --output text 2>$null
Check "Dashboard exists" ($dash -eq "training-dashboard")

$alarm = aws cloudwatch describe-alarms --alarm-names high-cpu-property-api --query "MetricAlarms[0].StateValue" --output text
Check "CPU alarm exists and is not firing" (($alarm -eq "OK") -or ($alarm -eq "INSUFFICIENT_DATA")) "(state = $alarm)"

$topic = aws sns list-topics --query "Topics[?contains(TopicArn,'training-alerts')].TopicArn | [0]" --output text
$sub = aws sns list-subscriptions-by-topic --topic-arn $topic --query "Subscriptions[0].SubscriptionArn" --output text
Check "SNS email subscription is confirmed" ($sub -like "arn:aws:sns:*") "($sub)"

# ---------------------------------------------------------------- Delivery
Write-Host "`n== Delivery (CI/CD, ECR) ==" -ForegroundColor Cyan

$attached = aws iam list-attached-role-policies --role-name github-deploy-role --query "AttachedPolicies[].PolicyName" --output json | ConvertFrom-Json
Check "Deploy role has no broad managed policies attached" (@($attached).Count -eq 0)

$imageCount = [int](aws ecr describe-images --repository-name property-api --query "length(imageDetails)" --output text)
Check "ECR repository contains an image" ($imageCount -ge 1) "($imageCount image(s))"

aws ecr get-lifecycle-policy --repository-name property-api *> $null
Check "ECR lifecycle rule exists" ($LASTEXITCODE -eq 0)

# ---------------------------------------------------------------- Summary
$color = if ($fail -eq 0) { "Green" } else { "Yellow" }
Write-Host "`n$pass passed, $fail failed" -ForegroundColor $color