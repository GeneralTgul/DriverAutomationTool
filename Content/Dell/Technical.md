# How the Dell support page option works

[← User guide](../../DELL-SUPPORT-PAGE.md)

The code is a region of its own before `Invoke-DATDellLatestDriverPackage` in
`DriverAutomationToolCore.psm1`. That function calls it in two places: after the DCU selection and
after the extraction.

## Order of a build

1. **DCU.** The newest driver of each kind is selected for the model's SystemIDs.
2. **Support page.** Edge opens Dell's site off-screen through the DevTools protocol, as the site
   refuses scripted clients and headless browsers. `Get-DATDellSupportDriverList` finds the
   [product](#which-product-is-the-model) and fetches its driver list from inside the page. The
   site sends the list with every letter shifted three places. The endpoint is undocumented, so
   this is the part most likely to break.
3. **Merge.** `Merge-DATDellSupportPageComponent` takes types `DRVR` and `UTIL` (the Intel chipset
   software is a `UTIL`), skips *Dell Command | Deploy* packs and anything that is not an `.exe`,
   and [picks the newest](#the-newest-release).
4. **Download.** From `downloads.dell.com` with the tool's own downloader, as `dl.dell.com` refuses
   scripted downloads. Files are checked against the page's SHA256.
5. **Extraction,** then the [checks against the driver pack](#after-extraction), then the WIM.

BIOS packages still come from the tool's own BIOS catalog.

## Which product is the model

One model name can match several products on Dell's site, or none. `Select-DATDellSupportProduct`
compares each candidate's downloads with DCU's releases for the model's SystemIDs. The BIOS decides
first, then the most shared release IDs, then the closest name. A product that shares nothing with
DCU is never used. A catalog name with two products is split on `/`.

`DellSupportProductCodes` overrides the lookup.

## The newest release

A DCU driver and a support page driver are the same driver when one of these holds, in this order:

1. They have the same release ID.
2. The page lists the DCU release among its older versions (`OtherVersions`, `Predecessor`). This
   follows Dell's renames, and the page's release is then the newer.
3. The file names match before the release ID.

Otherwise `Compare-DATDellRelease` decides:

1. The vendor's version number, part by part, with a missing part as 0.
2. The release date, when a version number is missing or both are the same. It comes second because
   Dell sometimes publishes an older driver again with a later date.
3. Dell's revision (`A08`), which starts over when a driver is renamed.

A driver in only one source is kept. Hardware variants, such as NVIDIA GPU families, are all kept.

## After extraction

Two names can still be one driver. `Select-DATDellSameInfRelease` leaves out the older of two when:

- they have the same set of INF files
- the older's INF files are a part of the newer's, which has all its hardware IDs
- they share INF files and hardware IDs, and the driver pack has none of the IDs only the older has

The driver pack is Dell's list of the model's devices, and is used to fill gaps:

- **A download that holds no driver** (no INF, CAT or SYS) is replaced by the pack's release, if the
  pack has it as a driver (`Add-DATDellDriverPackFallback`).
- **A pack driver is added** by `Add-DATDellDriverPackCoverage` when one of its hardware IDs
  - is the model's own (`SUBSYS_<SystemID>1028`) and the package has only an older driver for it, or
    an older extension INF of the same name
  - has no driver at all in the package, unless a newer INF of the same name dropped it
- **A release goes** when, with the pack's drivers added, Windows would pick it for none of its IDs.
  It stays if any of its IDs would be left without a driver.

INF files are ranked as Windows ranks two equal matches: the date in `DriverVer`, then the version.
Software components (`SWC\...`) and the IDs of other Dell models never bring a driver in. Extension
INFs are compared only with extension INFs.

The pack must match the catalog's MD5, and an `.exe` pack must be signed by Dell. If a pack exists
but cannot be read, the build counts as incomplete.

## When a build is skipped

The manifest keeps the release IDs of the last build. With the option on it also keeps
`supportBuildKey`: the file names, the driver pack and `$script:DATDellSupportBuildRules`. **Raise
that number when the rules after extraction change,** so that existing packages are built again.

A release that was left out counts as settled and does not cause a rebuild.

## With the option off

The support page and the driver pack are not read, no report is written and files are downloaded
again, as before. These changes apply whatever the option says:

| Change | Where |
|---|---|
| The version number picks the newest of DCU packages with the same name, before the date | `Select-DATDellLatestComponent` |
| An incomplete Dell build is never taken as unchanged | `Test-DATDellLatestSetUnchanged` |
| A Dell Update Package without a verified hash must be signed by Dell | `Invoke-DATDellLatestComponent` |
| An installer without a driver is recognised also when only the second extraction pass unpacks it (Dell and Lenovo) | `Invoke-DATLatestDriverExtract` |

## Tests

The files in `Tests` named `Dell*`, `EdgeStartRetry` and `KeptDownloads` are
plain PowerShell and run offline: `powershell -NoProfile -File .\Tests\DellSupportPageMerge.Tests.ps1`.
