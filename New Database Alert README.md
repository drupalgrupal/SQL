# New Database Alert for SQL Server

Email alert when a new database is created or restored on a SQL Server instance, with a reminder to add it to the Always On availability group.

## What it does

`NewDatabaseAlert_Install.sql` is a single installer script. It installs four parts, each only when its action flag is set to 1:

| Part | Name | Purpose |
|---|---|---|
| Table | `dbo.NewDatabaseAlertLog` | One row per database already reported. Existing databases are recorded as a baseline at install, so they are not emailed. |
| Procedure | `dbo.usp_NewDatabaseAlert` | Builds and sends the email. Run by hand it only previews. |
| Server trigger | `trg_NewDatabaseAlert` | Emails immediately on `CREATE DATABASE` (including `FOR ATTACH`) when the creator is a sysadmin. |
| Agent job | `DBA - New Database Alert` | Runs every 10 minutes. Covers `RESTORE DATABASE`, creators who are not sysadmin, and retries after a mail failure. |

Each email shows the database, who created it, the SQL Server version name and number, and the instance type (standalone, clustered or AG cluster). The follow-up step to add the database to the availability group appears only when Always On Availability Groups is enabled on the instance. Emails are sent as HTML so Outlook keeps each detail on its own line.

## Requirements

- SQL Server 2016 SP1 or later
- sysadmin
- Database Mail enabled
- SQL Server Agent running
- An admin database that is local and writable (`master` by default; not a database in an availability group)

## Install

1. Download and open the `[NewDatabaseAlert_Install.sql](https://github.com/drupalgrupal/SQL/blob/main/New%20Database%20Alert%20installer.sql)` and review the settings in section 1. Set `@Recipients` at minimum.
2. Run it as is. With all three action flags at 0 it changes nothing; it reports the current state and lists the user databases.
3. Set the three action flags in section 2 to 1 and run it again.
4. Preview what would be reported, without sending anything:
   ```sql
   EXEC master.dbo.usp_NewDatabaseAlert;
   ```
5. Create a test database and confirm the email arrives, then drop it.
6. Repeat on every replica that can become primary.

## Settings

| Setting | Default | Notes |
|---|---|---|
| `@AdminDatabase` | `master` | Where the table and procedure are created. Microsoft advises against user objects in `master`; use your DBA database if you have one. |
| `@MailProfile` | `NULL` | Optional. Empty or NULL uses the default Database Mail profile. If there is none, the installer warns and still installs. |
| `@Recipients` | placeholder | Required. Separate several addresses with `;`. |
| `@AvailabilityGroupName` | `NULL` | Optional. Named in the follow-up step when set; must match an availability group on the instance. |
| `@CustomMessage` | `NULL` | Optional. Text added at the end of every alert email. |
| `@JobName` | `DBA - New Database Alert` | |
| `@JobIntervalMinutes` | `10` | 1 to 60. |

Action flags: `@CreateTableAndProcedure`, `@CreateTrigger`, `@CreateAgentJob`. All default to 0.

## Good to know

- The mail profile, recipients and custom message are saved into the procedure. To change them, re-run the installer with `@CreateTableAndProcedure = 1`.
- An existing job with the same name, or an existing trigger that was disabled, is left as it is.
- With no mail profile and no default profile, nothing is lost: the job step fails with a warning and the email goes out once a profile exists.
- The job waits until a database is at least 60 seconds old, so the trigger gets to report it first.
- A sysadmin who creates a database sees an informational `Mail (Id: n) queued.` message.

## What is not reported

- A restore over an existing database (its create date does not change)
- Database snapshots
- Databases already in an availability group

A renamed database outside an availability group is reported as new, because a rename changes its create date.

## Remove

```sql
DROP TRIGGER trg_NewDatabaseAlert ON ALL SERVER;
EXEC msdb.dbo.sp_delete_job @job_name = N'DBA - New Database Alert';
DROP PROCEDURE dbo.usp_NewDatabaseAlert;   -- run in the admin database
DROP TABLE dbo.NewDatabaseAlertLog;        -- run in the admin database
```

## Test notes

Tested on:

- SQL Server 2022 and SQL Server 2025
- Standalone instances
- Availability group replicas

Not tested:

- SQL Server 2016 to 2019
- Failover cluster instances (the "Clustered" wording comes from `SERVERPROPERTY('IsClustered')` and was not exercised)

Please test in a non-production environment before relying on it.
