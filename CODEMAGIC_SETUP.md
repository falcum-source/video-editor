# Destinova Studio on Codemagic

For when GitHub's Macs won't take a build (Dec 15, 2026: "The job was not acquired by Runner of type hosted even
after multiple attempts"). Codemagic's free plan has about 500 Mac minutes a month. It uses `codemagic.yaml` in
this repository and only builds when you start it. About 5 minutes to set up, once.

## Step 1: Add the app
1. Go to https://codemagic.io and sign in (with GitHub, as for Destinova).
2. **Add application** → GitHub → `falcum-source/video-editor` → project type **Other** (any type that says
   *via codemagic.yaml*).

## Step 2: The Apple key
If you put the Apple key in **Teams → Global variables** for Destinova, it is already there: skip this step.
Otherwise, in the new app on Codemagic: **Environment variables**, and add these three, each in the group
**`app_store`**, with **Secret** ticked (the same values as the GitHub secrets):

| Name | Value |
|---|---|
| `APP_STORE_CONNECT_ISSUER_ID` | the Issuer ID |
| `APP_STORE_CONNECT_KEY_IDENTIFIER` | the Key ID |
| `APP_STORE_CONNECT_PRIVATE_KEY` | all of the `.p8` file |

No app ID is needed: the build finds the app by its bundle ID (`com.destinovacall.editor`).

## Step 3: Build
**Start new build** → branch **main** → pick a workflow → **Start new build**:
- **Check (simulator)**: builds the app and runs its tests in the iPhone simulator (about 10 to 15 minutes), to see
  whether it compiles. The log is in the build's artifacts.
- **TestFlight**: builds, signs and uploads it to App Store Connect. Apple then processes it for about 15 minutes.

Each TestFlight build makes and revokes an Apple certificate (as Destinova's builds do), so the emails from Apple
about that are normal.
