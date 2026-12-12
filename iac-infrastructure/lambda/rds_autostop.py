"""Zatrzymuje bazę, którą AWS sam uruchomił po 7 dniach od zatrzymania."""
import os

import boto3

AUTO_START = "exceeding the maximum allowed time being stopped"
STOPPED = "DB instance stopped"


def reason_to_skip(rds, ec2, db_id, project):
    """Zwraca powód pominięcia albo None, gdy bazę należy zatrzymać."""
    status = rds.describe_db_instances(DBInstanceIdentifier=db_id)["DBInstances"][0]["DBInstanceStatus"]
    if status != "available":
        return f"baza ma stan {status}"

    # Ostatnie zdarzenie decyduje: samoczynny start czy zwykłe uruchomienie (env-up)
    last_auto_start = last_stop = None
    pages = rds.get_paginator("describe_events").paginate(
        SourceIdentifier=db_id, SourceType="db-instance", Duration=14 * 24 * 60
    )
    for event in (e for page in pages for e in page["Events"]):
        if AUTO_START in event["Message"]:
            last_auto_start = max(last_auto_start or event["Date"], event["Date"])
        elif event["Message"] == STOPPED:
            last_stop = max(last_stop or event["Date"], event["Date"])
    if not last_auto_start or (last_stop and last_stop > last_auto_start):
        return "bazy nie uruchomił AWS"

    pages = ec2.get_paginator("describe_instances").paginate(
        Filters=[
            {"Name": "tag:Project", "Values": [project]},
            {"Name": "instance-state-name", "Values": ["pending", "running"]},
        ]
    )
    if any(page["Reservations"] for page in pages):
        return "EC2 działają, środowisko jest w użyciu"
    return None


def handler(event, context):
    db_id = os.environ["DB_INSTANCE_ID"]
    rds = boto3.client("rds")
    skip = reason_to_skip(rds, boto3.client("ec2"), db_id, os.environ["PROJECT"])
    if skip:
        result = f"Nic do zrobienia: {skip}"
    else:
        rds.stop_db_instance(DBInstanceIdentifier=db_id)
        result = f"Zatrzymuję {db_id}"
    print(result)
    return result
