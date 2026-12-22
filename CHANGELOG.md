# Changelog

This file lists the changes of each release of the product. The newest release is first.

## 1.2.3 - 2026-12-22

### Fixes

- The dashboard signs in with MSAL 5.32.0.
- Choose each target now offers v6 and v7 sizes to a Red Hat Enterprise Linux 8 machine, because Microsoft lists Red Hat 8.10 for MANA.

### After you update

- Run `azd up` on each installation, because an installation does not update without it.

## 1.2.2 - 2026-12-15

### Fixes

- The Verifying line now says Mellanox for a Mellanox adapter, and no longer calls that adapter not MANA.
- A count tile on the Overview and Reports pages is red, orange or green only when its count is more than zero.
- Each request of the quota check to the Azure retail price list now stops after 20 seconds, also when the answer stops in the middle.
- When the MANA driver download does not end in 10 minutes, the machine stops before the size changes, and nothing is installed.
- A run store request now stops at its time limit, also when the storage connection does not close at once.
- The Instance Metadata Service check on Windows counts its 70 seconds of tries on a clock that a time correction does not change.
- If the clock of a Linux machine changes during the validation, the IMDS check still does all its tries for 70 seconds.
- If the package manager does not end in 45 minutes during Update the kernel, the product stops it and rolls the machine back.
- The dashboard signs in with MSAL 5.31.2.

### After you update

- Run `azd up` on each installation, because an installation does not update without it.

## 1.2.1 - 2026-12-11

### Fixes

- The manual says that a rollback starts automatically on a failure, and it lists each case where a rollback stops, with what to do.
- The manual lists what a move keeps, for example the resource ID and each private IP address, and what can change.
- The README says that the product is a community tool, that Microsoft recommends Redeploy from image, and that a rollback starts on a failure.
- The manual says that v5 is a target that Microsoft fully supports, and that Microsoft fully supports a size series in the Extended stage.
- The Choose each target step and the wave settings no longer promise that a rollback completes, and say it is automatic on a failure.
- If Azure does not swap a data disk back and the product has no record of it, the stop says to use Restore this machine.

### After you update

- Run `azd up` on each installation, because an installation does not update without it.

## 1.2.0 - 2026-12-10

### Fixes

- When a kernel update cannot give a Linux machine a MANA driver, the stop names the cause, not "Choose Update the kernel".
- The product now keeps its hold on a machine while a script runs inside it for more than 15 minutes, for example a kernel update.
- The machine panel, the migration record and the report now say when a rollback or a restore gave a Linux machine its old kernel again.
- When you save the targets, the activity line now counts a machine whose only change is Update the kernel as changed.
- A Linux machine stops before the move when its kernel has no mlx4_core or mlx5_core driver and the target size can give the Mellanox adapter.
- On Oracle Linux 9, Red Hat Enterprise Linux 9 and their rebuilds, a move to v6 or v7 now starts on the default boot kernel.
- On an Oracle Linux machine on UEK R7, the activity log and the stop say that Microsoft does not list the UEK kernel for MANA.
- While a kernel update or another script runs inside a machine, the activity shows a line every 5 minutes.
- If the product cannot renew its hold on a machine during a script, the activity says so one time.
- Six workload types now have the name of a pattern from the Microsoft v6 and v7 discovery page.
- The workload type of a machine in an Azure CycleCloud cluster is now Customer-replaceable compute pools, as on the Microsoft discovery page.

### After you update

- Run `azd up` on each installation, because an installation does not update without it.

## 1.1.1 - 2026-11-27

### Security

These items come from the regular security review of the product.

- The product now refuses a direct call from a user with the Operator role that starts the machines in no wave after the plan sign-off.

### Fixes

- The pages, the refusals and the activity lines say "the product", "the service" or "the job" where they said "the engine", as the manual does.
- If the service no longer starts a restore or rollback whose disk swap is not complete, the activity line names the action that finishes it.
- A waiting wave and a refusal now name the job that holds the machine, for example Delete these disks, not always a restore.
- In the migration report, each row of Capacity and cost names its wave, its subscription, its region and its zone.
- If several machines join an on-demand capacity reservation at the same time, Release removes each of them from the capacity reservation group.
- If Azure does not answer the reads after it creates an on-demand capacity reservation, the wave editor shows Not confirmed with Release, not Failed.
- If Azure refuses the OS disk of a restore that keeps the original disk names, the machine stays stopped, with a record of each disk.
- When a restore that keeps the disk names starts again, it no longer keeps a disk with writes made after the safety copy.
- Try this machine again starts at Checking, unless Verifying failed in the current attempt and left the machine on its new size.
- The install uses the template modules container registry 0.13.3, Container Apps environment 0.17.1 and web site 0.24.1.
- While a restore, a finish, a return to the power state or a check of the volumes runs, another migration cannot take the machine.
- If a restore stops part way, the migration of the machine keeps it until a restore finishes, and another migration cannot take it.
- A scheduled wave starts only while its estimate fits the time left in its window, and never by itself after the window ends.

### After you update

- Run `azd up` on each installation, because an installation does not update without it.
- After a wave or a restore runs on this version, do not return to 1.1.0 or 1.0.0, because they cannot read the new records.

## 1.1.0 - 2026-11-23

### Security

We review the security of the product on a regular schedule. This release closes the items below. We have no report that anyone used them.

- **Names of the store folders.** A user with the Operator role could give a project or a run the name of a folder that the product keeps. A delete of that project or run then removed the kept migration records, the machine claims or a whole project. The product now refuses these names, and a delete removes one assessment, one migration or one empty project only.
- **The Windows boot task log.** On a Windows machine with an NVMe temporary disk, the boot task kept its log in `C:\Windows\Temp`. A local user of that machine could use this log to put their files into a protected folder. The boot task now keeps its log in the protected install folder of the product.
- **The app registration at install.** A member of your directory could make an app registration with the name of the install before the first `azd up`. The install then used that app registration, and that member could get the Administrator role. A new install now gives its app registrations a random key, and stops on an app registration with the same name.
- **The sign-off of a wave.** A user with the Operator role could remove the sign-off requirement of a wave with a save sent while the plan was first written. Only the Approver role can do this now, in all conditions.
- **A long Linux version number.** A Linux machine that reported a version number with too many digits stopped the assessment for every machine in scope. The product now reads that number as not known, holds that machine, and assesses the other machines.
- **The records for the Administrator.** A user with the Viewer role could read the kept migration records, the machine claims and the log of deleted migrations. Now only a user with the Administrator role can read them.
- **The acceptance of an assessment.** A second scan of an assessment could replace the scan that an Approver accepted. A migration could then be planned from a scan that no Approver read. The plan sign-off was still necessary before a machine changed. Planning now refuses an acceptance of a different scan.
- **The purge of deleted app registrations.** The install permanently deleted any deleted app registration with one of its names, also an app registration that it did not make. The install now purges only its own deleted app registration, and only when that app registration stops an update.

### Fixes

- A rollback or a restore of a retried machine now puts the machine back in the capacity reservation group of that attempt.
- The product sends a data disk update again only when Azure says that it is busy. A number such as 429 in a disk name or a machine name no longer causes a second try.
- **Delete this migration** now waits while the product reserves capacity or puts back a power state for that migration.
- An interim Ubuntu release, for example 24.10, is now a release that Microsoft does not list for MANA. The product offers no size that can give MANA, and names the release to upgrade to.
- When `azd down` stops with an error, type `azd down` again. If the resource group is gone, the product removes the two app registrations.
- The dashboard signs in with MSAL 5.30.0. The engine and the web service run on Azure PowerShell 17.0.0. The install uses current template modules and extension bundle 4.41.2.
- The wave editor and the web service refuse two wave names that are different only in letter case.
- When the run store refuses to read a lease, the **Migrations** page and the wave editor now show an error. Before, they showed the machine as not held.
- You can now delete a project that holds only its project document and its event log.
- An assessment now runs one scan at a time. The product keeps the scan that completes first.
- The product asks the Approver to accept the scan that the page shows. If the scan changed, the product records no acceptance.

### After you update

- Run `azd up` on each installation. An installation does not update without it.
- Version 1.0.0 put the older boot task on each Windows machine that it moved to a size with an NVMe temporary disk. Those machines keep the older boot task after you update. A later version adds a dashboard action that updates the boot task.

### Known limits

- The product warns when it finds SQL Server, but it does not read where tempdb is. If tempdb is on the temporary disk, SQL Server can fail to start after a move to an NVMe temporary disk or to none.
- On Linux, a volume that a person mounted with no fstab line is not mounted after the move.
- On Windows, a data disk set offline can come online after a move to NVMe.
- The product does not compare the disk IOPS and MBps limits of the old and new sizes.
- If a startup task for the NVMe temporary disk is already on a Windows machine, the product adds a second task.
- The product moves a machine that uses IP forwarding like any other machine, if it does not come from a Marketplace appliance image.
