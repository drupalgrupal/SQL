/*
README: https://github.com/drupalgrupal/SQL/blob/main/New%20Database%20Alert%20README.md
===============================================================================
 New Database Alert - installer
===============================================================================
 Emails the DBA team whenever a database is created on this instance.

 Every email shows the SQL Server version name and number and whether the
 instance is standalone, clustered or an AG cluster. The follow-up step to add
 the database to the AlwaysOn Availability Group is included only when
 AlwaysOn Availability Groups is enabled on the instance. Emails are sent as
 HTML so that Outlook keeps every detail on its own line (it runs plain-text
 lines together).

 What it installs (each part only when its action flag below is set to 1):

   1. Table      <AdminDatabase>.dbo.NewDatabaseAlertLog
                 One row per database already reported (name + create date).
                 On first install every existing database is recorded as a
                 baseline, so no email is sent for databases that already exist.

   2. Procedure  <AdminDatabase>.dbo.usp_NewDatabaseAlert
                 Builds and sends the email and records the database.
                 Run by hand it only previews (@SendMail defaults to 0).

   3. Trigger    trg_NewDatabaseAlert  (server level, FOR CREATE_DATABASE)
                 Sends the email immediately for CREATE DATABASE, including
                 CREATE DATABASE ... FOR ATTACH, with the login and command.
                 It acts only when the creator is a sysadmin and the admin
                 database is available; it stays silent otherwise, because an
                 error inside this trigger can cancel the CREATE DATABASE.
                 Creators see an informational "Mail (Id: n) queued." message.

   4. Agent job  "DBA - New Database Alert" (every 5 minutes by default)
                 The restore alert. CREATE_DATABASE triggers do not fire for
                 RESTORE DATABASE, so this job reports any database that is
                 online, not in an availability group, and not yet in the log.
                 On an instance without availability groups that is every new
                 database (the email simply has no follow-up step).
                 It also reports what the trigger skipped (a non-sysadmin
                 creator, a mail failure) and retries until the email is queued.
                 The job alone covers every case; the trigger adds immediacy.

 What is not reported: a restore over an existing database (its create date
 does not change), database snapshots, and databases already in an
 availability group. A renamed database outside an availability group is
 reported as new, because a rename changes its create date.

 With all three action flags at 0 the script changes nothing. It only reports
 the current state and lists the user databases on the instance.

 Requirements: SQL Server 2016 SP1 or later, sysadmin, Database Mail enabled,
 SQL Server Agent running, and an admin database that is local and writable on
 this instance (master by default; not a database in an availability group).
 Microsoft advises against keeping user objects in master, so set
 @AdminDatabase to your DBA database if you have one; the table and procedure
 in master are not copied to other replicas and need master to be backed up.

 Mail profile: @MailProfile is optional. Left NULL or empty, emails go through
 the default Database Mail profile: the default public profile, otherwise the
 default private profile of the msdb dbo user (the same choice sp_send_dbmail
 makes for a sysadmin). The default is looked up at send time. If there is
 none, the installer prints a warning and still installs; alerts then wait,
 and the Agent job step fails with the same warning whenever a database is
 waiting to be reported, until a default profile exists.

 Run it on every replica that can become primary.

 Upgrading: if an earlier version was installed in another admin database (for
 example AdminDBA), either keep @AdminDatabase set to that database, or run
 with all three flags set to 1 so the trigger and the job step are pointed at
 the new database. The new database gets a fresh baseline of every database
 that exists at that moment, so nothing is emailed twice - but a database the
 old job had not reported yet is never emailed. Run the old preview first
 (EXEC <old database>.dbo.usp_NewDatabaseAlert;) and deal with what it lists.
 The table and procedure left in the old database are then unused and can be
 dropped.

 Tested on:
 - SQL Server 2025 Standard Edition (CU11, standalone) on WIndows.
 - SQL Server 2022 Developer Edition (CU20, standalone and with AlwaysOn enabled
   and one single-replica availability group) on Linux. 
 - Not tested on SQL Server versions 2016-2019.

===============================================================================
*/
SET NOCOUNT ON;
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;   -- saved with the trigger, which reads EVENTDATA() through XML methods
SET ANSI_PADDING, ANSI_WARNINGS, ARITHABORT, CONCAT_NULL_YIELDS_NULL ON;   -- do not inherit legacy session settings

-------------------------------------------------------------------------------
-- 1. Settings - review every value
-------------------------------------------------------------------------------
DECLARE @AdminDatabase         sysname        = N'master';
DECLARE @MailProfile           sysname        = NULL;    -- optional: NULL or empty = the default Database Mail profile
DECLARE @Recipients            nvarchar(4000) = N'<dba-team@yourdomain.com>';   -- separate several addresses with ;
DECLARE @AvailabilityGroupName sysname        = NULL;    -- optional: named in the follow-up step when set
DECLARE @CustomMessage         nvarchar(max)  = NULL;    -- optional: text added at the end of every alert email
DECLARE @JobName               sysname        = N'DBA - New Database Alert';
DECLARE @JobIntervalMinutes    int            = 5;

-------------------------------------------------------------------------------
-- 2. Actions - all 0 = report only, nothing is changed
-------------------------------------------------------------------------------
DECLARE @CreateTableAndProcedure bit = 1;   -- table (with baseline) and procedure in @AdminDatabase
DECLARE @CreateTrigger           bit = 1;   -- server-level CREATE_DATABASE trigger
DECLARE @CreateAgentJob          bit = 1;   -- scheduled check that covers restores

-------------------------------------------------------------------------------
-- 3. Current state (read-only)
-------------------------------------------------------------------------------
DECLARE @sql            nvarchar(max);
DECLARE @exec           nvarchar(400) = QUOTENAME(@AdminDatabase) + N'.sys.sp_executesql';
DECLARE @TriggerName    sysname       = N'trg_NewDatabaseAlert';
DECLARE @TableFullName  nvarchar(600) = QUOTENAME(@AdminDatabase) + N'.dbo.NewDatabaseAlertLog';
DECLARE @ProcFullName   nvarchar(600) = QUOTENAME(@AdminDatabase) + N'.dbo.usp_NewDatabaseAlert';
DECLARE @ProductVersion nvarchar(128) = CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion'));
DECLARE @Major          int           = CONVERT(int, PARSENAME(@ProductVersion, 4));
DECLARE @Build          int           = CONVERT(int, PARSENAME(@ProductVersion, 2));

DECLARE @AdminDbOk      bit = CASE WHEN DB_ID(@AdminDatabase) IS NOT NULL
                                    AND DATABASEPROPERTYEX(@AdminDatabase, 'Status') = N'ONLINE'
                                    AND DATABASEPROPERTYEX(@AdminDatabase, 'Updateability') = N'READ_WRITE'
                                   THEN 1 ELSE 0 END;
DECLARE @AdminDbInAg    bit = CASE WHEN EXISTS (SELECT 1 FROM sys.databases
                                                WHERE name = @AdminDatabase AND group_database_id IS NOT NULL)
                                   THEN 1 ELSE 0 END;
DECLARE @MailEnabled    bit = CASE WHEN EXISTS (SELECT 1 FROM sys.configurations
                                                WHERE name = N'Database Mail XPs' AND value_in_use = 1)
                                   THEN 1 ELSE 0 END;
SET @MailProfile   = NULLIF(LTRIM(RTRIM(@MailProfile)), N'');
SET @CustomMessage = NULLIF(LTRIM(RTRIM(@CustomMessage)), N'');
DECLARE @ProfileExists  bit = CASE WHEN EXISTS (SELECT 1 FROM msdb.dbo.sysmail_profile WHERE name = @MailProfile)
                                   THEN 1 ELSE 0 END;

-- The default profile sp_send_dbmail picks for a sysadmin when no profile name is passed:
-- a default public profile, or a default private profile of the msdb dbo user.
DECLARE @DefaultProfile sysname;
SELECT TOP (1) @DefaultProfile = p.name
FROM msdb.dbo.sysmail_principalprofile AS pp
JOIN msdb.dbo.sysmail_profile AS p ON p.profile_id = pp.profile_id
OUTER APPLY (SELECT dp.principal_id FROM msdb.sys.database_principals AS dp WHERE dp.sid = pp.principal_sid) AS u
WHERE pp.is_default = 1
  AND (pp.principal_sid = 0x00 OR u.principal_id = 1)
ORDER BY CASE WHEN pp.principal_sid = 0x00 THEN 0 ELSE 1 END;   -- public first, as sp_send_dbmail does for a sysadmin

DECLARE @NoProfileWarning nvarchar(400) = CASE WHEN @MailProfile IS NULL AND @DefaultProfile IS NULL THEN
    N'WARNING: @MailProfile is empty and no default Database Mail profile is configured. '
  + N'Alert emails cannot be sent until a default profile exists or @MailProfile is set.' END;
DECLARE @TableExists    bit = CASE WHEN OBJECT_ID(@TableFullName, N'U') IS NOT NULL THEN 1 ELSE 0 END;
DECLARE @ProcExists     bit = CASE WHEN OBJECT_ID(@ProcFullName, N'P') IS NOT NULL THEN 1 ELSE 0 END;
DECLARE @TriggerState   nvarchar(20) = (SELECT CASE WHEN is_disabled = 1 THEN N'Exists (DISABLED)' ELSE N'Exists (enabled)' END
                                        FROM sys.server_triggers WHERE name = @TriggerName);
DECLARE @JobState       nvarchar(20) = (SELECT CASE WHEN enabled = 1 THEN N'Exists (enabled)' ELSE N'Exists (DISABLED)' END
                                        FROM msdb.dbo.sysjobs WHERE name = @JobName);
-- An earlier install may point at a different admin database.
DECLARE @JobStepDatabase sysname     = (SELECT TOP (1) st.database_name
                                        FROM msdb.dbo.sysjobs AS j
                                        JOIN msdb.dbo.sysjobsteps AS st ON st.job_id = j.job_id
                                        WHERE j.name = @JobName
                                        ORDER BY st.step_id);
-- 1 only when the job has exactly one step and it is the T-SQL step this installer creates.
DECLARE @JobIsOurs      bit          = CASE WHEN (SELECT COUNT(*)
                                                  FROM msdb.dbo.sysjobs AS j
                                                  JOIN msdb.dbo.sysjobsteps AS st ON st.job_id = j.job_id
                                                  WHERE j.name = @JobName) = 1
                                             AND EXISTS (SELECT 1
                                                         FROM msdb.dbo.sysjobs AS j
                                                         JOIN msdb.dbo.sysjobsteps AS st ON st.job_id = j.job_id
                                                         WHERE j.name = @JobName
                                                           AND st.step_id = 1
                                                           AND st.subsystem = N'TSQL'
                                                           AND st.command = N'EXEC dbo.usp_NewDatabaseAlert @SendMail = 1;')
                                            THEN 1 ELSE 0 END;
DECLARE @TriggerCallsProc bit        = (SELECT CASE WHEN CHARINDEX(@ProcFullName, m.definition) > 0 THEN 1 ELSE 0 END
                                        FROM sys.server_triggers AS t
                                        JOIN sys.server_sql_modules AS m ON m.object_id = t.object_id
                                        WHERE t.name = @TriggerName);
DECLARE @IsClustered    bit = ISNULL(CONVERT(int, SERVERPROPERTY('IsClustered')), 0);
DECLARE @IsHadrEnabled  bit = ISNULL(CONVERT(int, SERVERPROPERTY('IsHadrEnabled')), 0);
DECLARE @AgentState     nvarchar(60) = (SELECT TOP (1) status_desc FROM sys.dm_server_services
                                        WHERE servicename LIKE N'SQL Server Agent%');
DECLARE @AgList         nvarchar(max);
DECLARE @AgName         sysname = N'';
WHILE 1 = 1
BEGIN
    SELECT TOP (1) @AgName = ag.name FROM sys.availability_groups AS ag WHERE ag.name > @AgName ORDER BY ag.name;
    IF @@ROWCOUNT = 0 BREAK;
    SET @AgList = ISNULL(@AgList + N', ', N'') + @AgName;
END;

SELECT s.CheckItem, s.CurrentState
FROM (VALUES
    ( 1, N'Server',                    CONVERT(nvarchar(128), SERVERPROPERTY('ServerName')) + N' (' + @ProductVersion + N')'),
    ( 2, N'Admin database',            @AdminDatabase + CASE WHEN DB_ID(@AdminDatabase) IS NULL THEN N' - NOT FOUND'
                                                             WHEN @AdminDbOk = 0 THEN N' - not online and writable'
                                                             WHEN @AdminDbInAg = 1 THEN N' - WARNING: in an availability group (read-only on secondaries)'
                                                             ELSE N' - online and writable' END),
    ( 3, N'Database Mail',             CASE WHEN @MailEnabled = 1 THEN N'Enabled' ELSE N'NOT enabled (Database Mail XPs = 0)' END),
    ( 4, N'Mail profile',              CASE WHEN @MailProfile IS NOT NULL
                                            THEN @MailProfile + CASE WHEN @ProfileExists = 1 THEN N' - found' ELSE N' - NOT FOUND' END
                                            WHEN @DefaultProfile IS NOT NULL
                                            THEN N'(not set) - the default profile will be used: ' + @DefaultProfile
                                            ELSE N'(not set) - WARNING: no default Database Mail profile is configured' END),
    ( 5, N'Recipients',                @Recipients),
    ( 6, N'SQL Server Agent',          ISNULL(@AgentState, N'Unknown')),
    ( 7, N'Instance type',             CASE WHEN @IsClustered = 1 THEN N'Clustered (failover cluster instance)'
                                            WHEN @IsHadrEnabled = 1 AND @AgList IS NOT NULL THEN N'AG cluster'
                                            ELSE N'Standalone' END
                                       + CASE WHEN @IsHadrEnabled = 1 THEN N', AlwaysOn Availability Groups enabled - follow-up step will be in the email'
                                              ELSE N', AlwaysOn Availability Groups not enabled - no follow-up step in the email' END),
    ( 8, N'Availability groups',       ISNULL(@AgList, N'None found on this instance')),
    ( 9, N'Custom message',            ISNULL(LEFT(@CustomMessage, 200), N'(not set)')),
    (10, N'Table',                     @TableFullName + CASE WHEN @TableExists = 1 THEN N' - exists' ELSE N' - not installed' END),
    (11, N'Procedure',                 @ProcFullName + CASE WHEN @ProcExists = 1 THEN N' - exists' ELSE N' - not installed' END),
    (12, N'Trigger',                   @TriggerName + N' - ' + ISNULL(@TriggerState, N'not installed')
                                       + CASE WHEN @TriggerCallsProc = 0 THEN N' - WARNING: does not call ' + @ProcFullName ELSE N'' END),
    (13, N'Agent job',                 @JobName + N' - ' + ISNULL(@JobState, N'not installed')
                                       + CASE WHEN @JobState IS NOT NULL AND @JobIsOurs = 0
                                              THEN N' - WARNING: not the single-step job this installer creates'
                                              WHEN @JobStepDatabase <> @AdminDatabase
                                              THEN N' - WARNING: runs in ' + QUOTENAME(@JobStepDatabase) + N', not ' + QUOTENAME(@AdminDatabase)
                                              ELSE N'' END),
    (14, N'Requested: table/procedure', CASE WHEN @CreateTableAndProcedure = 1 THEN N'YES' ELSE N'No (report only)' END),
    (15, N'Requested: trigger',        CASE WHEN @CreateTrigger = 1 THEN N'YES' ELSE N'No (report only)' END),
    (16, N'Requested: Agent job',      CASE WHEN @CreateAgentJob = 1 THEN N'YES' ELSE N'No (report only)' END)
) AS s (SortOrder, CheckItem, CurrentState)
ORDER BY s.SortOrder;

-- User databases as they stand now. On first install these become the baseline (no email is sent for them).
SELECT d.name       AS DatabaseName,
       d.create_date AS CreateDate,
       d.state_desc AS DatabaseState,
       CASE WHEN d.group_database_id IS NULL THEN 'No' ELSE 'Yes' END AS InAvailabilityGroup
FROM sys.databases AS d
WHERE d.database_id > 4
  AND d.source_database_id IS NULL
ORDER BY CASE WHEN d.group_database_id IS NULL THEN 0 ELSE 1 END, d.name;

IF @NoProfileWarning IS NOT NULL
    RAISERROR(N'%s', 10, 1, @NoProfileWarning) WITH NOWAIT;

IF @CreateTableAndProcedure = 0 AND @CreateTrigger = 0 AND @CreateAgentJob = 0
BEGIN
    PRINT 'Report only: no action flag is set, so nothing was changed.';
    RETURN;
END;

-------------------------------------------------------------------------------
-- 4. Validation - stops before any change if something is missing
-------------------------------------------------------------------------------
DECLARE @Errors TABLE (ErrorText nvarchar(400) NOT NULL);

IF IS_SRVROLEMEMBER('sysadmin') <> 1
    INSERT @Errors VALUES (N'Run this script as a member of the sysadmin role.');
IF @Major < 13 OR (@Major = 13 AND @Build < 4001)
    INSERT @Errors VALUES (N'SQL Server 2016 SP1 or later is required (CREATE OR ALTER).');
IF @AdminDbOk = 0
    INSERT @Errors VALUES (N'Admin database ' + QUOTENAME(@AdminDatabase) + N' must exist and be online and writable.');
IF @Recipients IS NULL OR @Recipients NOT LIKE N'%_@_%' OR @Recipients LIKE N'%[<>]%'
    INSERT @Errors VALUES (N'Set @Recipients to the real email address or distribution list.');
IF @MailProfile IS NOT NULL AND @ProfileExists = 0
    INSERT @Errors VALUES (N'@MailProfile is not an existing Database Mail profile. Correct it, or leave it NULL to use the default profile.');
IF @MailEnabled = 0
    INSERT @Errors VALUES (N'Database Mail is not enabled on this instance (Database Mail XPs = 0).');
IF @JobIntervalMinutes IS NULL OR @JobIntervalMinutes NOT BETWEEN 1 AND 60
    INSERT @Errors VALUES (N'@JobIntervalMinutes must be between 1 and 60.');
IF @AvailabilityGroupName IS NOT NULL
   AND NOT EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = @AvailabilityGroupName)
    INSERT @Errors VALUES (N'@AvailabilityGroupName does not match an availability group on this instance.');
IF @CreateTableAndProcedure = 0 AND (@CreateTrigger = 1 OR @CreateAgentJob = 1) AND (@TableExists = 0 OR @ProcExists = 0)
    INSERT @Errors VALUES (N'The trigger and the job need the table and procedure. Set @CreateTableAndProcedure = 1 as well.');

IF EXISTS (SELECT 1 FROM @Errors)
BEGIN
    SELECT ErrorText AS NothingWasChanged_FixTheseFirst FROM @Errors;
    RAISERROR(N'Validation failed. Nothing was changed. See the result set for details.', 16, 1);
    RETURN;
END;

DECLARE @FollowUp nvarchar(600) =
      N'Manually add the newly created database into the SQL Server''s AlwaysOn Availability Group'
    + ISNULL(N' ' + QUOTENAME(@AvailabilityGroupName), N'') + N'.';

-------------------------------------------------------------------------------
-- 5. Table (with baseline) and procedure
-------------------------------------------------------------------------------
IF @CreateTableAndProcedure = 1
BEGIN
    SET @sql = N'
IF OBJECT_ID(N''dbo.NewDatabaseAlertLog'', N''U'') IS NULL
BEGIN
    CREATE TABLE dbo.NewDatabaseAlertLog
    (
        DatabaseName sysname       NOT NULL CONSTRAINT PK_NewDatabaseAlertLog PRIMARY KEY,
        CreateDate   datetime      NULL,
        DetectedBy   varchar(30)   NOT NULL,
        CreatedBy    nvarchar(256) NULL,
        EmailSent    bit           NOT NULL,
        RecordedAt   datetime2(0)  NOT NULL CONSTRAINT DF_NewDatabaseAlertLog_RecordedAt DEFAULT (SYSDATETIME())
    );

    INSERT dbo.NewDatabaseAlertLog (DatabaseName, CreateDate, DetectedBy, CreatedBy, EmailSent)
    SELECT d.name, d.create_date, ''Baseline'', NULL, 0
    FROM sys.databases AS d
    WHERE d.database_id > 4
      AND d.source_database_id IS NULL;

    PRINT ''Created dbo.NewDatabaseAlertLog and recorded '' + CONVERT(varchar(12), @@ROWCOUNT) + '' existing database(s) as the baseline.'';
END
ELSE
    PRINT ''dbo.NewDatabaseAlertLog already exists - left unchanged (no new baseline).'';';
    EXEC @exec @sql;

    SET @sql = N'
CREATE OR ALTER PROCEDURE dbo.usp_NewDatabaseAlert
    @DatabaseName sysname       = NULL,   -- supplied by the trigger; NULL = check every database
    @CreatedBy    nvarchar(256) = NULL,   -- supplied by the trigger
    @CommandText  nvarchar(max) = NULL,   -- supplied by the trigger
    @SendMail     bit           = 0       -- 0 = preview only: no email, nothing recorded
AS
BEGIN
    SET NOCOUNT ON;
    SET ANSI_WARNINGS, CONCAT_NULL_YIELDS_NULL ON;   -- the email text relies on NULL + text = NULL

    -- Written by the installer. Re-run the installer with @CreateTableAndProcedure = 1 to change them.
    DECLARE @MailProfile   sysname        = NULLIF(N''{{MailProfile}}'', N'''');   -- NULL = default Database Mail profile
    DECLARE @Recipients    nvarchar(4000) = N''{{Recipients}}'';
    DECLARE @FollowUp      nvarchar(600)  = N''{{FollowUp}}'';
    DECLARE @CustomMessage nvarchar(max)  = NULLIF(N''{{CustomMessage}}'', N'''');

    DECLARE @ServerName sysname = CONVERT(sysname, SERVERPROPERTY(''ServerName''));
    DECLARE @CrLf       nchar(2) = NCHAR(13) + NCHAR(10);

    -- Version name is the start of @@VERSION, for example "Microsoft SQL Server 2022".
    DECLARE @VersionText   nvarchar(400) = @@VERSION;
    DECLARE @Cut           int           = CHARINDEX(N'' ('', @VersionText);
    IF @Cut = 0 SET @Cut = CHARINDEX(N'' - '', @VersionText);
    DECLARE @VersionName   nvarchar(128) = RTRIM(CASE WHEN @Cut > 1 THEN LEFT(@VersionText, @Cut - 1) ELSE N''Microsoft SQL Server'' END);
    DECLARE @VersionNumber nvarchar(128) = CONVERT(nvarchar(128), SERVERPROPERTY(''ProductVersion''));

    -- Standalone, clustered (failover cluster instance) or AG cluster. The follow-up step depends only on
    -- AlwaysOn Availability Groups being enabled on the instance.
    DECLARE @IsClustered   bit = ISNULL(CONVERT(int, SERVERPROPERTY(''IsClustered'')), 0);
    DECLARE @IsHadrEnabled bit = ISNULL(CONVERT(int, SERVERPROPERTY(''IsHadrEnabled'')), 0);
    DECLARE @AgList        nvarchar(1000);
    DECLARE @AgName        sysname = N'''';
    WHILE @IsHadrEnabled = 1
    BEGIN
        SELECT TOP (1) @AgName = ag.name FROM sys.availability_groups AS ag WHERE ag.name > @AgName ORDER BY ag.name;
        IF @@ROWCOUNT = 0 BREAK;
        SET @AgList = LEFT(ISNULL(@AgList + N'', '', N'''') + @AgName, 1000);
    END;
    DECLARE @InstanceType  nvarchar(1200) =
          CASE WHEN @IsClustered = 1 THEN N''Clustered (failover cluster instance)''
               WHEN @IsHadrEnabled = 1 AND @AgList IS NOT NULL THEN N''AG cluster''
               ELSE N''Standalone'' END
        + CASE WHEN @IsHadrEnabled = 0 THEN N''''
               WHEN @AgList IS NULL THEN N'' - AlwaysOn Availability Groups is enabled, but no availability group exists on this instance yet''
               ELSE N'' - AlwaysOn Availability Groups enabled, availability groups: '' + @AgList END;

    -- sp_send_dbmail is always given a profile name. Called without one when no default profile exists, it
    -- falls back to a Windows-group lookup that leaves the caller''s transaction uncommittable, and inside
    -- the trigger that cancels the CREATE DATABASE (tested). So the default is resolved here instead:
    -- the default public profile first, then the default private profile of the msdb dbo user.
    DECLARE @ProfileToUse sysname = @MailProfile;
    IF @ProfileToUse IS NULL
        SELECT TOP (1) @ProfileToUse = p.name
        FROM msdb.dbo.sysmail_principalprofile AS pp
        JOIN msdb.dbo.sysmail_profile AS p ON p.profile_id = pp.profile_id
        OUTER APPLY (SELECT dp.principal_id FROM msdb.sys.database_principals AS dp WHERE dp.sid = pp.principal_sid) AS u
        WHERE pp.is_default = 1
          AND (pp.principal_sid = 0x00 OR u.principal_id = 1)
        ORDER BY CASE WHEN pp.principal_sid = 0x00 THEN 0 ELSE 1 END;
    DECLARE @NoProfileWarning nvarchar(300) =
        N''WARNING: no mail profile was set at install and no default Database Mail profile is configured. Alert emails cannot be sent.'';

    DECLARE @Found TABLE
    (
        DatabaseName        sysname       NOT NULL PRIMARY KEY,
        CreateDate          datetime      NULL,
        CreatedBy           nvarchar(256) NULL,
        HowCreated          nvarchar(40)  NOT NULL,
        DetectedBy          varchar(30)   NOT NULL,
        InAvailabilityGroup bit           NOT NULL
    );

    IF @DatabaseName IS NOT NULL
    BEGIN
        -- Called by the CREATE_DATABASE trigger for one database. Database snapshots are ignored.
        IF NOT EXISTS (SELECT 1 FROM sys.databases AS d WHERE d.name = @DatabaseName AND d.source_database_id IS NOT NULL)
            INSERT @Found (DatabaseName, CreateDate, CreatedBy, HowCreated, DetectedBy, InAvailabilityGroup)
            VALUES (@DatabaseName,
                    (SELECT d.create_date FROM sys.databases AS d WHERE d.name = @DatabaseName),
                    @CreatedBy, N''CREATE DATABASE'', ''CREATE_DATABASE trigger'', 0);
    END
    ELSE
    BEGIN
        -- Scheduled check. A database is new when its name and create date are not in the log.
        -- Restoring to a new name sets a new create date; restoring over an existing database keeps it.
        -- Databases still restoring are left for a later run. Databases created in the last minute are
        -- left for the next run so the trigger gets to report them first.
        INSERT @Found (DatabaseName, CreateDate, CreatedBy, HowCreated, DetectedBy, InAvailabilityGroup)
        SELECT d.name,
               d.create_date,
               ISNULL(r.user_name, SUSER_SNAME(d.owner_sid) + N'' (current database owner)''),
               CASE WHEN r.restore_date IS NULL THEN N''Not captured'' ELSE N''RESTORE DATABASE'' END,
               ''Scheduled check'',
               CASE WHEN d.group_database_id IS NULL THEN 0 ELSE 1 END
        FROM sys.databases AS d
        OUTER APPLY (SELECT TOP (1) rh.user_name, rh.restore_date
                     FROM msdb.dbo.restorehistory AS rh
                     WHERE rh.destination_database_name COLLATE DATABASE_DEFAULT = d.name COLLATE DATABASE_DEFAULT
                       AND rh.restore_type = ''D''
                       AND rh.restore_date BETWEEN DATEADD(MINUTE, -1, d.create_date) AND DATEADD(MINUTE, 1, d.create_date)
                     ORDER BY rh.restore_history_id DESC) AS r
        WHERE d.database_id > 4
          AND d.source_database_id IS NULL
          AND NOT EXISTS (SELECT 1
                          FROM dbo.NewDatabaseAlertLog AS k
                          WHERE k.DatabaseName = d.name COLLATE DATABASE_DEFAULT
                            AND k.CreateDate = d.create_date)
          AND (   d.group_database_id IS NOT NULL
               OR (d.state = 0 AND d.create_date <= DATEADD(SECOND, -60, GETDATE())));
    END;

    IF @SendMail = 0
    BEGIN
        IF @ProfileToUse IS NULL
            RAISERROR(N''%s'', 10, 1, @NoProfileWarning) WITH NOWAIT;

        SELECT f.DatabaseName, f.CreateDate, f.CreatedBy, f.HowCreated, f.DetectedBy,
               CASE WHEN f.InAvailabilityGroup = 1
                    THEN ''Would record only (already in an availability group)''
                    WHEN @IsHadrEnabled = 1 THEN ''Would send email with the follow-up step''
                    ELSE ''Would send email without the follow-up step (AlwaysOn not enabled)'' END AS PreviewAction
        FROM @Found AS f
        ORDER BY f.DatabaseName;
        RETURN;
    END;

    DECLARE @Name sysname, @Created datetime, @By nvarchar(256), @How nvarchar(40), @Detected varchar(30), @InAg bit;
    DECLARE @Subject nvarchar(255), @Body nvarchar(max), @Sent bit, @Record bit, @MailRc int;
    DECLARE @Failures int = 0, @FirstError nvarchar(1000);

    DECLARE FoundCursor CURSOR LOCAL FAST_FORWARD FOR
        SELECT DatabaseName, CreateDate, CreatedBy, HowCreated, DetectedBy, InAvailabilityGroup
        FROM @Found
        ORDER BY DatabaseName;

    OPEN FoundCursor;
    FETCH NEXT FROM FoundCursor INTO @Name, @Created, @By, @How, @Detected, @InAg;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        BEGIN TRY
            SET @Sent = 0;
            SET @Record = 1;

            IF @InAg = 0 AND @ProfileToUse IS NULL
            BEGIN
                -- Nothing to send with: leave the database unrecorded so it is retried.
                SET @Record = 0;
                SET @Failures += 1;
                IF @FirstError IS NULL SET @FirstError = @NoProfileWarning;
            END
            ELSE IF @InAg = 0
            BEGIN
                SET @Subject = LEFT(N''New database created on '' + @ServerName + N'': '' + @Name, 255);
                SET @Body =
                      N''A new database, '' + @Name + N'', was ''
                    + CASE WHEN @How = N''RESTORE DATABASE'' THEN N''restored'' ELSE N''created'' END
                    + N'' on '' + @ServerName
                    + N'' by '' + ISNULL(@By, N''a login that was not captured'')
                    + N'' at '' + ISNULL(CONVERT(nvarchar(19), @Created, 120) + N'' (server time)'', N''a time that was not captured'')
                    + N''.'' + @CrLf + @CrLf
                    + CASE WHEN @IsHadrEnabled = 1 THEN N''Follow-up step: '' + @FollowUp + @CrLf + @CrLf ELSE N'''' END
                    + N''SQL Server version: '' + @VersionName + @CrLf
                    + N''Version number: '' + @VersionNumber + @CrLf
                    + N''Instance type: '' + @InstanceType + @CrLf
                    + N''How it was created: '' + @How + @CrLf
                    + N''Detected by: '' + @Detected
                    + ISNULL(@CrLf + N''Command: '' + LEFT(@CommandText, 4000), N'''')
                    + ISNULL(@CrLf + @CrLf + @CustomMessage, N'''');

                -- Sent as HTML: Outlook removes "extra" line breaks from plain-text messages and runs the
                -- lines together. Every value is HTML-encoded first, then each line break becomes <br>.
                SET @Body = REPLACE(REPLACE(REPLACE(@Body, N''&'', N''&amp;''), N''<'', N''&lt;''), N''>'', N''&gt;'');
                SET @Body = REPLACE(REPLACE(@Body, @CrLf, NCHAR(10)), NCHAR(13), NCHAR(10));
                SET @Body = N''<html><body><div style="font-family:Segoe UI,Arial,sans-serif;font-size:10.5pt">''
                          + REPLACE(@Body, NCHAR(10), N''<br>'' + @CrLf)
                          + N''</div></body></html>'';

                EXEC @MailRc = msdb.dbo.sp_send_dbmail
                     @profile_name = @ProfileToUse,
                     @recipients   = @Recipients,
                     @subject      = @Subject,
                     @body         = @Body,
                     @body_format  = ''HTML'';

                IF @MailRc <> 0
                    RAISERROR(N''sp_send_dbmail returned %d without queuing the email.'', 16, 1, @MailRc);

                SET @Sent = 1;
            END;

            -- Recorded only after the email was queued, so a failed send is retried by the next scheduled check.
            IF @Record = 1
            BEGIN
                UPDATE dbo.NewDatabaseAlertLog
                SET CreateDate = @Created,
                    DetectedBy = @Detected,
                    CreatedBy  = @By,
                    EmailSent  = @Sent,
                    RecordedAt = SYSDATETIME()
                WHERE DatabaseName = @Name;

                IF @@ROWCOUNT = 0
                    INSERT dbo.NewDatabaseAlertLog (DatabaseName, CreateDate, DetectedBy, CreatedBy, EmailSent)
                    VALUES (@Name, @Created, @Detected, @By, @Sent);
            END;
        END TRY
        BEGIN CATCH
            SET @Failures += 1;
            IF @FirstError IS NULL SET @FirstError = LEFT(ERROR_MESSAGE(), 1000);
        END CATCH;

        FETCH NEXT FROM FoundCursor INTO @Name, @Created, @By, @How, @Detected, @InAg;
    END;

    CLOSE FoundCursor;
    DEALLOCATE FoundCursor;

    -- Fails the Agent job step so the problem is visible in job history. Nothing is raised when the
    -- trigger is the caller (@DatabaseName supplied): the trigger must never return an error.
    IF @Failures > 0 AND @DatabaseName IS NULL
        RAISERROR(N''New database alert: %d database(s) could not be reported and will be retried on the next run. First error: %s'',
                  16, 1, @Failures, @FirstError);
END;';

    SET @sql = REPLACE(@sql, N'{{MailProfile}}',   REPLACE(CONVERT(nvarchar(max), ISNULL(@MailProfile, N'')), N'''', N''''''));
    SET @sql = REPLACE(@sql, N'{{Recipients}}',    REPLACE(CONVERT(nvarchar(max), @Recipients), N'''', N''''''));
    SET @sql = REPLACE(@sql, N'{{FollowUp}}',      REPLACE(CONVERT(nvarchar(max), @FollowUp), N'''', N''''''));
    SET @sql = REPLACE(@sql, N'{{CustomMessage}}', REPLACE(ISNULL(@CustomMessage, N''), N'''', N''''''));   -- last, so its text is never re-scanned
    EXEC @exec @sql;
    PRINT 'Created or updated ' + @ProcFullName + '.';
END;

-------------------------------------------------------------------------------
-- 6. Server-level trigger (immediate email for CREATE DATABASE)
-------------------------------------------------------------------------------
IF @CreateTrigger = 1
BEGIN
    SET @sql = N'
CREATE OR ALTER TRIGGER ' + QUOTENAME(@TriggerName) + N'
ON ALL SERVER
FOR CREATE_DATABASE
AS
BEGIN
    SET NOCOUNT ON;

    -- IMPORTANT: an error that leaves the transaction uncommittable here cancels the CREATE DATABASE
    -- itself (tested: a creator without access to the admin database got Msg 3616 and no database).
    -- XACT_ABORT is ON by default inside a trigger; OFF lets the CATCH block absorb ordinary failures
    -- (for example a Database Mail error) without an error reaching the creator.
    SET XACT_ABORT OFF;

    BEGIN TRY
        -- Act only when it is known to be possible: the creator is a sysadmin and the admin database,
        -- procedure and table are available. Everyone else is reported by the scheduled check.
        IF ISNULL(IS_SRVROLEMEMBER(''sysadmin''), 0) <> 1
            RETURN;
        IF ISNULL(CONVERT(nvarchar(60), DATABASEPROPERTYEX(N''{{AdminDatabaseLiteral}}'', ''Status'')), N'''') <> N''ONLINE''
           OR ISNULL(CONVERT(nvarchar(60), DATABASEPROPERTYEX(N''{{AdminDatabaseLiteral}}'', ''Updateability'')), N'''') <> N''READ_WRITE''
            RETURN;
        IF OBJECT_ID(N''{{ProcLiteral}}'', N''P'') IS NULL
           OR OBJECT_ID(N''{{TableLiteral}}'', N''U'') IS NULL
            RETURN;

        -- EVENTDATA() is read with XML methods, which need these session options whatever the caller uses.
        SET ANSI_PADDING, ANSI_WARNINGS, ARITHABORT, CONCAT_NULL_YIELDS_NULL ON;
        SET NUMERIC_ROUNDABORT OFF;

        DECLARE @Event xml = EVENTDATA();
        DECLARE @DatabaseName sysname       = @Event.value(N''(/EVENT_INSTANCE/DatabaseName)[1]'', N''nvarchar(128)'');
        DECLARE @LoginName    nvarchar(256) = @Event.value(N''(/EVENT_INSTANCE/LoginName)[1]'', N''nvarchar(256)'');
        DECLARE @CommandText  nvarchar(max) = @Event.value(N''(/EVENT_INSTANCE/TSQLCommand/CommandText)[1]'', N''nvarchar(max)'');

        EXEC {{ProcIdentifier}}
             @DatabaseName = @DatabaseName,
             @CreatedBy    = @LoginName,
             @CommandText  = @CommandText,
             @SendMail     = 1;
    END TRY
    BEGIN CATCH
        -- Deliberately silent: the scheduled check reports anything not recorded here.
    END CATCH;
END;';
    -- Names inside string literals have their quotes doubled; the EXEC target is used as it is.
    SET @sql = REPLACE(@sql, N'{{AdminDatabaseLiteral}}', REPLACE(@AdminDatabase, N'''', N''''''));
    SET @sql = REPLACE(@sql, N'{{ProcLiteral}}',          REPLACE(@ProcFullName,  N'''', N''''''));
    SET @sql = REPLACE(@sql, N'{{TableLiteral}}',         REPLACE(@TableFullName, N'''', N''''''));
    SET @sql = REPLACE(@sql, N'{{ProcIdentifier}}',       @ProcFullName);
    EXEC sys.sp_executesql @sql;

    IF EXISTS (SELECT 1
               FROM sys.server_triggers AS t
               JOIN sys.server_sql_modules AS m ON m.object_id = t.object_id
               WHERE t.name = @TriggerName AND m.uses_quoted_identifier = 1 AND t.is_disabled = 0)
        PRINT 'Created or updated server trigger ' + @TriggerName + ' (enabled, QUOTED_IDENTIFIER ON).';
    ELSE
        RAISERROR(N'Server trigger %s was created but is disabled or was saved with QUOTED_IDENTIFIER OFF. Check it before relying on it.', 16, 1, @TriggerName);
END;

-------------------------------------------------------------------------------
-- 7. Agent job (restore alert and safety net)
-------------------------------------------------------------------------------
IF @CreateAgentJob = 1
BEGIN
    DECLARE @JobCommand nvarchar(max) = N'EXEC dbo.usp_NewDatabaseAlert @SendMail = 1;';

    IF EXISTS (SELECT 1 FROM msdb.dbo.sysjobs WHERE name = @JobName)
    BEGIN
        IF @JobStepDatabase = @AdminDatabase
            PRINT 'Agent job "' + @JobName + '" already exists - left unchanged.';
        ELSE IF @JobIsOurs = 1
        BEGIN
            -- Installed earlier against another admin database: point the step at the current one.
            DECLARE @StepRc int;
            EXEC @StepRc = msdb.dbo.sp_update_jobstep
                 @job_name      = @JobName,
                 @step_id       = 1,
                 @database_name = @AdminDatabase;
            IF @StepRc <> 0
                RAISERROR(N'Agent job "%s": the step could not be pointed at the new admin database. Check the job.', 16, 1, @JobName);
            ELSE
                PRINT 'Agent job "' + @JobName + '" already exists - step 1 now runs in ' + QUOTENAME(@AdminDatabase)
                    + ' (was ' + QUOTENAME(@JobStepDatabase) + '). Schedule and enabled state left unchanged.';
        END
        ELSE
            RAISERROR(N'Agent job "%s" already exists but is not the single-step job this installer creates, so it was left unchanged. Rename it or set @JobName to another name.', 16, 1, @JobName);
    END
    ELSE
    BEGIN
        DECLARE @JobId        uniqueidentifier;
        DECLARE @JobOwner     sysname       = SUSER_SNAME(0x01);   -- sa, whatever it has been renamed to
        DECLARE @ScheduleName sysname       = @JobName + N' - every ' + CONVERT(nvarchar(4), @JobIntervalMinutes) + N' min';

        BEGIN TRY
            BEGIN TRANSACTION;

            EXEC msdb.dbo.sp_add_job
                 @job_name         = @JobName,
                 @enabled          = 1,
                 @description      = N'Emails the DBA team about databases that are online, not in an availability group and not yet reported (covers RESTORE DATABASE, which CREATE_DATABASE triggers do not see).',
                 @owner_login_name = @JobOwner,
                 @job_id           = @JobId OUTPUT;

            EXEC msdb.dbo.sp_add_jobstep
                 @job_id        = @JobId,
                 @step_name     = N'Report new databases',
                 @subsystem     = N'TSQL',
                 @database_name = @AdminDatabase,
                 @command       = @JobCommand;

            EXEC msdb.dbo.sp_add_jobschedule
                 @job_id               = @JobId,
                 @name                 = @ScheduleName,
                 @freq_type            = 4,     -- daily
                 @freq_interval        = 1,
                 @freq_subday_type     = 4,     -- minutes
                 @freq_subday_interval = @JobIntervalMinutes;

            EXEC msdb.dbo.sp_add_jobserver
                 @job_id      = @JobId,
                 @server_name = N'(local)';

            COMMIT TRANSACTION;
            PRINT 'Created Agent job "' + @JobName + '" (every ' + CONVERT(varchar(4), @JobIntervalMinutes) + ' minutes).';
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
            THROW;
        END CATCH;
    END;
END;

IF @NoProfileWarning IS NOT NULL
    RAISERROR(N'%s', 10, 1, @NoProfileWarning) WITH NOWAIT;

PRINT 'Done.';

/*
-------------------------------------------------------------------------------
 Preview what the scheduled check would report (no email, nothing recorded):

     EXEC master.dbo.usp_NewDatabaseAlert;

 Remove everything (run each statement deliberately):

     DROP TRIGGER trg_NewDatabaseAlert ON ALL SERVER;
     EXEC msdb.dbo.sp_delete_job @job_name = N'DBA - New Database Alert';
     DROP PROCEDURE dbo.usp_NewDatabaseAlert;      -- in the admin database
     DROP TABLE dbo.NewDatabaseAlertLog;           -- in the admin database
-------------------------------------------------------------------------------
*/
