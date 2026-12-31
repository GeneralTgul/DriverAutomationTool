# Dell drivers from Dell's support page

An option for Dell **Latest Drivers** builds. Driver Automation Tool (DAT) compares the Dell
Command Update (DCU) catalog with the model's *Drivers & Downloads* page on dell.com, packages the
newest release of each driver and checks the result against Dell's driver pack. It is off by default.

[Turn it on](#turn-it-on) · [The report](#the-report) · [Limitations](#limitations) · [Troubleshooting](#troubleshooting) · [How it works](Content/Dell/Technical.md)

## Example: Dell Pro 14 Plus PB14250

Of the **27 drivers** in this package, 21 came from DCU, five from the support page and one from
the driver pack.

- **Three additions** that DCU lacks: the chipset software `C3XRM`, the Dell Wireless 5934e modem
  `KNP7D` and the smartcard keyboard driver `MTM06`.
- **Two updates:** `XWJMM` replaced DCU's Intel Management Engine `M6WYJ`, and `64Y84` replaced
  DCU's ControlVault3 `222KD`.
- **One addition from the driver pack:** Intel graphics `W8X2C`, for hardware IDs the newer
  release `G3KPN` lacks.
- **One release left out:** the older Intel graphics `6F6N1` installs the same INF files as `G3KPN`.

![HTML report for the Dell Pro 14 Plus PB14250, with what each source contributed](Content/Screenshots/DellSupportPageHtmlReport.png)

## Turn it on

You need:

- an **x64** build in a signed-in Windows session, as DAT opens Microsoft Edge off-screen
- access to `www.dell.com` and `downloads.dell.com`
- long paths enabled (`LongPathsEnabled` under
  `HKLM\SYSTEM\CurrentControlSet\Control\FileSystem`); DAT warns if they are off

1. In **Common Settings → Build & Packaging**, set **Driver Package Build Type** to **Latest Drivers**.
2. Enable **Dell: latest versions from Dell's support page**.

   ![The option under Common Settings](Content/Screenshots/DellSupportPageToggle.png)

3. Select a Dell model and Windows version. For a first run, choose **Download Only**: DAT
   downloads and extracts the drivers and writes the reports, without creating a package.
4. Open the HTML report named in the build log. To create a package, select your deployment
   platform and build again.

The option also applies to [scheduled and headless builds](#can-i-schedule-a-build).

## The report

Every build writes a report to `C:\ProgramData\Driver Automation Tool\Logs\DellDriverSources\` by
default. The files of one run share the prefix `<model>_<OS>_<time>`:

| File | Content |
|---|---|
| `.html` | The report as a web page. It works offline |
| `.csv` | One row per driver: the choice, the reason, and what each source had |
| `_HardwareIds.csv` | One row per hardware ID: which INF in the driver pack and in the package installs on it |

The hardware ID file is written after extraction, so a build skipped as unchanged has none.

### Web page

Select *Only rows where the sources differ* and read the **Package** column first.

- **Green:** the package has the files from this source.
- **Yellow:** the package has other files. *Replaced by &lt;id&gt; (same release ID)* in the driver
  pack column means the downloaded file was used instead of the pack's copy.
- **Red:** this source lacks the driver. The package can still have it from another source.

### Driver CSV

What the package got (`Included_`), DCU (`DCU_`), the support page (`SupportPage_`) and the driver
pack (`DriverPack_`) have the same columns: `Id`, `Version`, `ReleaseDate` and `Importance`, and for
the three sources also `Type`. The first row describes the driver pack itself.

| Column | Content |
|---|---|
| `Included` | `Yes` or `No` |
| `Included_Id` | The release in the package. On a `No` row, the release that replaced or covers it |
| `Included_Source` | `DCU`, `Support page`, `DCU and support page` or `Driver pack` |
| `Result` | Why, see below |
| `Match_Driver` | How two releases were found to be one driver: release ID, Dell's older versions, file name, INF files or hardware IDs |
| `Match_Newest` | What decided which is newest: Dell's older versions, version, date or revision |
| `_HardwareIdCount` | The number of x64 hardware IDs, for the driver pack and the package |
| `Note` | Renames, dropped hardware IDs and other details |

| `Result` | Meaning |
|---|---|
| `Same release` | DCU and the support page have the same release |
| `Support page newer`, `DCU newer - DCU kept` | The newer of the two is packaged |
| `Only on support page - added`, `Only in DCU - kept` | One source has the driver |
| `From the driver pack - ...` | Taken from the driver pack: the download holds no driver, the package lacks the hardware, or the pack has a newer extension INF |
| `... - left out` | An older or covered release, an application, or a file that is not a Dell Update Package |
| `Covered by the package - not needed` | Only in the driver pack, and the package has every hardware ID |
| `Not needed - left out on purpose` | Only in the driver pack. The IDs the package lacks were dropped by a newer INF, are software components or belong to another model |
| `Only in driver pack - not in package` | The package lacks hardware IDs without such a reason. Check whether a device needs the driver |

To check one device, copy its hardware ID from Device Manager and search for it in the web page or
in `_HardwareIds.csv`.

## Limitations

- **If the support page cannot be read**, DAT stops that model and continues with the next. It
  never falls back to DCU alone. With package type *All*, the model's BIOS package stops too.
- **If the driver pack cannot be read**, the build counts as incomplete: a deployed package is kept
  and the next run builds again. If Dell has no pack for the model, the build continues without
  the comparison.
- **Coverage depends on Dell's data.** A driver missing from all three sources is not found, and
  extra drivers can come in, as a driver pack lists hardware for several models.
- **Not verified on physical devices.** The comparison reads INF files. Test a package on the
  target model before deployment.

## Troubleshooting

### Can I schedule a build?

Yes, with **Run only when user is logged on** in Task Scheduler. Dell's site needs a normal Edge
window, so a service, SYSTEM or a task set to *Run whether user is logged on or not* does not work.

The window and the headless script read `DellLatestDriverSource` under
`HKLM\SOFTWARE\DriverAutomationTool`: `SupportPage` is on, `DCU` or no value is off.

### The support page cannot be read

- **Access Denied:** open [Dell Support](https://www.dell.com/support) in Edge in the same Windows
  session.
- **Edge timed out:** DAT stops its own Edge after 30 seconds and tries once more. Check the log for
  the second attempt.
- **No product matches:** set the model's product code in the registry value
  `DellSupportProductCodes`, as `Model=product-code`, one per line or separated by `;`.
- **The site opens but DAT cannot read the list:** Dell may have changed the page. Turn the option
  off to build from DCU alone.

### Hardware IDs are missing from the report

- **No `_HardwareIds.csv`:** the build was skipped as unchanged. Select **Force Update**.
- **No driver pack data:** look for *The driver pack could not be read* in the log. It gives the
  reason and Dell's own log.
- **One ID is missing:** check that it belongs to the model. Driver packs list other models' IDs too.

### A download fails

The failure report names the file and the reason. A file with the wrong hash is skipped. A Dell
Update Package without a hash is only run when it is signed by Dell.

Files are kept between builds when *Clean temporary storage on exit* is off. DAT then downloads only
what changed, but the files take several gigabytes per model.

### An older release is included

It covers hardware that the newer one lacks. See `Match_Driver`, `Match_Newest` and `Note` in the CSV.
