#!/usr/bin/env python3

import glob
import json
import os


CONFIG_NAME = ".devmodulerc"
INPUT_DIR = "src"

SCRIPTS_DIR = os.path.dirname(os.path.realpath(__file__))


def findAndReplace(directory, find, replace):
    for path, _, files in os.walk(os.path.abspath(directory)):
        if path == SCRIPTS_DIR:
            continue

        for filename in files:
            filepath = os.path.join(path, filename)

            try:
                with open(filepath, encoding="utf-8") as f:
                    content = f.read()
            except UnicodeDecodeError:
                pass

            newContent = content.replace(find, replace)

            if content != newContent:
                print(filepath, "updated")

                with open(filepath, "w") as f:
                    f.write(newContent)

                os.system(f'git add {filepath}')


def main():
    print("This utility will walk you through the setup of your Dev Module.\n")

    with open(CONFIG_NAME) as f:
        config = json.load(f)
        oldName = config["name"]
        oldRepo = config["repo"]

        print(f"Name of the Dev Module (current: {oldName})")
        name = input("name: ")

        print(f"Repository for the Dev Module (current: {oldRepo})")
        repo = input("repo: ")

        print(f"[info] Replacing occurrances of '{oldName}' with '{name}'...")
        findAndReplace(os.getcwd(), oldName, name)

        print(f"[info] Replacing occurrances of '{oldRepo}' with '{repo}'...")
        findAndReplace(os.getcwd(), oldRepo, repo)

        print(f"[info] Renaming folders and files containing '{oldName}'...")
        for file in glob.glob(os.path.join(INPUT_DIR, f"**/*{oldName}*"), recursive=True):
            newPath = file.replace(oldName, name)
            print(file, "->", newPath)
            os.system(f"git mv {file} {newPath}")

        print("[info] Your Dev Module has been successfully initialized!")


if __name__ == "__main__":
    main()
