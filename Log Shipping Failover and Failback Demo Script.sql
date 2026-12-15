/* ============================================================================
   Log shipping failover and failback without a new full backup - demo
   Run on a TEST instance only, one step at a time, from a query window
   connected to master.

   One instance plays both servers:
     LSDemo_A = the database on "Server A" (starts as the primary)
     LSDemo_B = the database on "Server B" (starts as the standby)

   Backup files use bare file names, so SQL Server writes them to the
   instance's default backup folder.
   ============================================================================ */

------------------------------------------------------------------------------
-- STEP 1: Create the test database (Server A, the primary)
------------------------------------------------------------------------------
USE master;
GO
CREATE DATABASE LSDemo_A;
GO
ALTER DATABASE LSDemo_A SET RECOVERY FULL;
GO
CREATE TABLE LSDemo_A.dbo.Orders
(
    OrderID   int IDENTITY(1,1) PRIMARY KEY,
    Note      varchar(60) NOT NULL,
    CreatedAt datetime2(0) NOT NULL DEFAULT SYSDATETIME()
);
GO
INSERT INTO LSDemo_A.dbo.Orders (Note) VALUES ('1 - before log shipping starts');
GO

------------------------------------------------------------------------------
-- STEP 2: Set up the standby (Server B) from a full backup.
--         This is the ONLY full backup in the whole demo.
------------------------------------------------------------------------------
BACKUP DATABASE LSDemo_A TO DISK = N'LSDemo_full.bak' WITH INIT;
GO

-- Both databases live on one instance here, so the copy needs its own file names.
-- On two real servers you would not need the MOVE lines.
DECLARE @DataFile nvarchar(260) = CONVERT(nvarchar(260), SERVERPROPERTY('InstanceDefaultDataPath')) + N'LSDemo_B.mdf';
DECLARE @LogFile  nvarchar(260) = CONVERT(nvarchar(260), SERVERPROPERTY('InstanceDefaultLogPath'))  + N'LSDemo_B_log.ldf';

RESTORE DATABASE LSDemo_B FROM DISK = N'LSDemo_full.bak'
WITH NORECOVERY,
     MOVE N'LSDemo_A'     TO @DataFile,
     MOVE N'LSDemo_A_log' TO @LogFile;
GO

------------------------------------------------------------------------------
-- STEP 3: Normal log shipping, A -> B
------------------------------------------------------------------------------
INSERT INTO LSDemo_A.dbo.Orders (Note) VALUES ('2 - A is primary, shipping to B');
GO
BACKUP LOG LSDemo_A TO DISK = N'LSDemo_log_1.trn' WITH INIT;
GO
RESTORE LOG LSDemo_B FROM DISK = N'LSDemo_log_1.trn' WITH NORECOVERY;
GO

-- Who is who right now?  A = ONLINE (primary), B = RESTORING (standby)
SELECT name, state_desc FROM sys.databases WHERE name IN (N'LSDemo_A', N'LSDemo_B') ORDER BY name;
GO

------------------------------------------------------------------------------
-- STEP 4: Fail over, A -> B
------------------------------------------------------------------------------
INSERT INTO LSDemo_A.dbo.Orders (Note) VALUES ('3 - last change on A before failover');
GO

-- The key step. Back up the tail of the log WITH NORECOVERY.
-- This captures the last changes AND leaves A in the RESTORING state,
-- which is exactly the state a standby needs to be in.
-- Run it from master. It fails if any session, including yours, is using LSDemo_A.
BACKUP LOG LSDemo_A TO DISK = N'LSDemo_log_2_tail.trn' WITH INIT, NORECOVERY;
GO

-- Restore that last backup on B and bring B online.
RESTORE LOG LSDemo_B FROM DISK = N'LSDemo_log_2_tail.trn' WITH RECOVERY;
GO

-- Roles are now swapped.  A = RESTORING (standby), B = ONLINE (primary)
SELECT name, state_desc FROM sys.databases WHERE name IN (N'LSDemo_A', N'LSDemo_B') ORDER BY name;
SELECT OrderID, Note FROM LSDemo_B.dbo.Orders ORDER BY OrderID;   -- rows 1, 2, 3
GO

------------------------------------------------------------------------------
-- STEP 5: Log shipping in the other direction, B -> A.
--         No full backup, no re-initialization.
------------------------------------------------------------------------------
INSERT INTO LSDemo_B.dbo.Orders (Note) VALUES ('4 - B is primary, shipping to A');
GO
BACKUP LOG LSDemo_B TO DISK = N'LSDemo_log_3.trn' WITH INIT;
GO
RESTORE LOG LSDemo_A FROM DISK = N'LSDemo_log_3.trn' WITH NORECOVERY;
GO

------------------------------------------------------------------------------
-- STEP 6: Fail back, B -> A.  Same two commands as Step 4, other direction.
------------------------------------------------------------------------------
INSERT INTO LSDemo_B.dbo.Orders (Note) VALUES ('5 - last change on B before failback');
GO
BACKUP LOG LSDemo_B TO DISK = N'LSDemo_log_4_tail.trn' WITH INIT, NORECOVERY;
GO
RESTORE LOG LSDemo_A FROM DISK = N'LSDemo_log_4_tail.trn' WITH RECOVERY;
GO

-- Back where we started.  A = ONLINE (primary), B = RESTORING (standby)
SELECT name, state_desc FROM sys.databases WHERE name IN (N'LSDemo_A', N'LSDemo_B') ORDER BY name;
SELECT OrderID, Note FROM LSDemo_A.dbo.Orders ORDER BY OrderID;   -- rows 1 to 5
GO

------------------------------------------------------------------------------
-- STEP 7: Normal log shipping again, A -> B
------------------------------------------------------------------------------
INSERT INTO LSDemo_A.dbo.Orders (Note) VALUES ('6 - A is primary again, shipping to B');
GO
BACKUP LOG LSDemo_A TO DISK = N'LSDemo_log_5.trn' WITH INIT;
GO
RESTORE LOG LSDemo_B FROM DISK = N'LSDemo_log_5.trn' WITH NORECOVERY;
GO

------------------------------------------------------------------------------
-- STEP 8: Proof. List every backup taken during the demo, in order.
--         Expect 1 full backup (type D) and 5 log backups (type L). Each log backup's first_lsn
--         equals the last_lsn of the log backup before it, even where the
--         database name changes from A to B and back.
------------------------------------------------------------------------------
SELECT database_name, type, first_lsn, last_lsn
FROM msdb.dbo.backupset
WHERE database_name IN (N'LSDemo_A', N'LSDemo_B')
ORDER BY backup_set_id;
GO

------------------------------------------------------------------------------
-- CLEANUP: Remove everything the demo created
------------------------------------------------------------------------------
USE master;
GO
DROP DATABASE IF EXISTS LSDemo_A;
DROP DATABASE IF EXISTS LSDemo_B;
GO
EXEC msdb.dbo.sp_delete_database_backuphistory @database_name = N'LSDemo_A';
EXEC msdb.dbo.sp_delete_database_backuphistory @database_name = N'LSDemo_B';
GO

-- The backup files are not removed by T-SQL. Delete these six files by hand
-- from the default backup folder:
--   LSDemo_full.bak, LSDemo_log_1.trn, LSDemo_log_2_tail.trn,
--   LSDemo_log_3.trn, LSDemo_log_4_tail.trn, LSDemo_log_5.trn
SELECT SERVERPROPERTY('InstanceDefaultBackupPath') AS default_backup_folder;
GO
