# AgriPass Robot Setup

Open a terminal (**Ctrl + Alt + T**), then paste this (**Ctrl + Shift + V**) and press **Enter**:

```bash
bash <(wget -qO- https://raw.githubusercontent.com/AgriPass/agripass-robot-setup/main/bootstrap.sh)
```

To copy it, use the copy icon in the top-right corner of the box above.

---

Sets up a new robot PC, starting from a fresh **Ubuntu 24.04** installation.

## Before you start

- The PC is connected to the internet.
- You know the **robot's name**, for example `Beta 2.2`. The computer's name is made from it (`beta-2-2`).
- You have a **phone with email** to send the robot's key to the AgriPass support team. No GitHub account is needed.
- You know this PC's user password.

## What happens

1. Automatic updates are turned off, so they can't take over the PC or change the driver during setup. Then you're asked for the robot's name.
2. The robot creates its own keys (GitHub and remote access) and shows a **key request**: the robot's name and its keys, as text and as a **QR code**. A copy is saved on the Desktop as `<computer-name>-github-key.txt`.
3. **Send the request to the AgriPass support team.** Scan the QR code in the window with your phone camera and tap **Open in Mail**: the subject and keys are already written. In **To**, replace `enter-support-address@agripass.invalid` with the support team's address and tap **Send**. Or send the Desktop file.
   Support adds the GitHub key to the software repository (read-only) and the remote access key to AgriPass remote access. The robot then gets its **remote access number** by itself; only if support hasn't added that key yet does the setup ask you for the number near the end.
4. **While support adds the key,** the robot sets up the system: it asks for the **time zone** and an **AnyDesk password**, then installs VS Code, the NVIDIA driver, Docker and AnyDesk, and sets up automatic login and the desktop.
5. The robot checks every 20 seconds and continues by itself as soon as the key works. It then downloads the AgriPass software into `~/git/agripass-robot`.
6. It asks you to **reboot**. After the reboot it logs in by itself and continues: it builds the software (the first time takes a while), asks for the **model file** (Cancel = later), and opens the **RHIC app**.

Time zone, AnyDesk and the model file can be skipped with **Cancel**; setup finishes without them and asks again the next time you run it.

**If support can't add the key right away,** press "Stop - continue later". Once they confirm, run the same command again; it picks up from where it stopped.

You can safely run the command again if it was interrupted; it skips what is already done. Run it again to repair anything that broke later.

**To check a robot** without changing anything:

```bash
bash ~/.local/state/agripass-setup/bootstrap.sh --doctor
```
A log is kept in `~/.local/state/agripass-setup/bootstrap.log`.

## If you can't copy the command

Click **`bootstrap.sh`** in the file list above, then the **download** button (Download raw file). Then run this in a terminal:

```bash
bash ~/Downloads/bootstrap.sh
```

## Options

Set these before the command if you need them:

| Variable | Default | Meaning |
|---|---|---|
| `AGRIPASS_BRANCH` | the newest release, e.g. `v1.4.4` (`develop` until a release can be set up; a re-run keeps the robot's branch) | Branch to download |
| `AGRIPASS_CLONE_DIR` | `~/git/agripass-robot` | Where to put the software |
| `AGRIPASS_NO_GUI=1` | off | Ask questions in the terminal instead of in windows |

Example:

```bash
AGRIPASS_BRANCH=develop bash <(wget -qO- https://raw.githubusercontent.com/AgriPass/agripass-robot-setup/main/bootstrap.sh)
```

---

## For the support team

`support/add_robot_deploy_key.sh` adds a robot's key request as a read-only deploy key (needs admin rights on the repository and the `gh` CLI).

---

*This repository is public: it holds the setup scripts only, never IPs, passwords or keys. The robot software lives in the private `agripass-robot` repository.*
