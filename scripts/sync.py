#!/usr/bin/env python3

from glob import glob
import json
import os
import shutil
import tempfile

CONFIG_NAME = ".devmodulerc"
TEMPLATE_REPO_URL = "https://github.com/Roblox/dev-module-template"


def main():
    temp = tempfile.TemporaryDirectory()

    with open(CONFIG_NAME) as f:
        config = json.load(f)

    print(f"[info] Cloning template repo from {TEMPLATE_REPO_URL}...")
    os.system(f"git clone {TEMPLATE_REPO_URL} {temp.name}")

    # Remove the .git dir so there's no chance of accidentally overwriting
    # the one in the current repo
    shutil.rmtree(os.path.join(temp.name, ".git"))

    patterns = config["syncedTemplateFiles"]

    for pattern in patterns:
        for path in glob(os.path.join(temp.name, pattern)):
            relativePath = os.path.relpath(path, temp.name)

            print("[info] updating", relativePath)

            if os.path.isdir(path):
                if os.path.exists(relativePath):
                    shutil.rmtree(relativePath)
                shutil.copytree(path, relativePath, dirs_exist_ok=True)
            else:
                if os.path.exists(relativePath):
                    os.remove(relativePath)
                shutil.copyfile(path, relativePath)

    print("[info] Successfully synced latest files from template")


if __name__ == "__main__":
    main()
