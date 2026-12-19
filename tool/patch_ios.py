#!/usr/bin/env python3
"""Patch Runner.xcodeproj: add NodeRunner, bootstrap.js, NodeMobile.xcframework.

Idempotent: safe to run repeatedly (CI runs it after flutter pub get).
Expects ios/Frameworks/NodeMobile.xcframework to exist at build time.
"""
import pathlib
import re
import sys

PBX = pathlib.Path(__file__).resolve().parent.parent / "ios/Runner.xcodeproj/project.pbxproj"

IDS = {
    "noderunner_h": "AA0000000000000000000001",
    "noderunner_mm": "AA0000000000000000000002",
    "noderunner_mm_build": "AA0000000000000000000003",
    "bootstrap": "AA0000000000000000000004",
    "bootstrap_build": "AA0000000000000000000005",
    "nodemobile": "AA0000000000000000000006",
    "nodemobile_link": "AA0000000000000000000007",
    "nodemobile_embed": "AA0000000000000000000008",
}


def insert_after(text: str, anchor: str, line: str) -> str:
    if line.strip() in text:
        return text
    if anchor not in text:
        raise SystemExit(f"anchor not found: {anchor}")
    return text.replace(anchor, anchor + line, 1)


def main() -> None:
    text = PBX.read_text()
    i = IDS

    # PBXBuildFile entries
    anchor = "/* Begin PBXBuildFile section */\n"
    text = insert_after(text, anchor,
        f"\t\t{i['noderunner_mm_build']} /* NodeRunner.mm in Sources */ = {{isa = PBXBuildFile; fileRef = {i['noderunner_mm']} /* NodeRunner.mm */; }};\n")
    text = insert_after(text, anchor,
        f"\t\t{i['bootstrap_build']} /* bootstrap.js in Resources */ = {{isa = PBXBuildFile; fileRef = {i['bootstrap']} /* bootstrap.js */; }};\n")
    text = insert_after(text, anchor,
        f"\t\t{i['nodemobile_link']} /* NodeMobile.xcframework in Frameworks */ = {{isa = PBXBuildFile; fileRef = {i['nodemobile']} /* NodeMobile.xcframework */; }};\n")
    text = insert_after(text, anchor,
        f"\t\t{i['nodemobile_embed']} /* NodeMobile.xcframework in Embed Frameworks */ = {{isa = PBXBuildFile; fileRef = {i['nodemobile']} /* NodeMobile.xcframework */; settings = {{ATTRIBUTES = (CodeSignOnCopy, RemoveHeadersOnCopy, ); }}; }};\n")

    # PBXFileReference entries
    anchor = "/* Begin PBXFileReference section */\n"
    text = insert_after(text, anchor,
        f"\t\t{i['noderunner_h']} /* NodeRunner.h */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.c.h; path = NodeRunner.h; sourceTree = \"<group>\"; }};\n")
    text = insert_after(text, anchor,
        f"\t\t{i['noderunner_mm']} /* NodeRunner.mm */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.cpp.objcpp; path = NodeRunner.mm; sourceTree = \"<group>\"; }};\n")
    text = insert_after(text, anchor,
        f"\t\t{i['bootstrap']} /* bootstrap.js */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.javascript; path = bootstrap.js; sourceTree = \"<group>\"; }};\n")
    text = insert_after(text, anchor,
        f"\t\t{i['nodemobile']} /* NodeMobile.xcframework */ = {{isa = PBXFileReference; lastKnownFileType = wrapper.xcframework; name = NodeMobile.xcframework; path = \"../Frameworks/NodeMobile.xcframework\"; sourceTree = \"<group>\"; }};\n")

    # Runner group children
    anchor = "\t\t\t\t74858FAD1ED2DC5600515810 /* Runner-Bridging-Header.h */,\n"
    for key, name in [("noderunner_h", "NodeRunner.h"), ("noderunner_mm", "NodeRunner.mm"),
                      ("bootstrap", "bootstrap.js"), ("nodemobile", "NodeMobile.xcframework")]:
        text = insert_after(text, anchor, f"\t\t\t\t{i[key]} /* {name} */,\n")

    # Embed Frameworks phase files
    text = re.sub(
        r"(9705A1C41CF9048500538489 /\* Embed Frameworks \*/ = \{\n(?:.*\n)*?\t\t\tfiles = \(\n)",
        lambda m: m.group(1) if i["nodemobile_embed"] in text[m.end():m.end()+200]
        else m.group(1) + f"\t\t\t\t{i['nodemobile_embed']} /* NodeMobile.xcframework in Embed Frameworks */,\n",
        text, count=1)

    # Frameworks phase files (Runner target: 97C146EB...)
    text = re.sub(
        r"(97C146EB1CF9000F007C117D /\* Frameworks \*/ = \{\n(?:.*\n)*?\t\t\tfiles = \(\n)",
        lambda m: m.group(1) + f"\t\t\t\t{i['nodemobile_link']} /* NodeMobile.xcframework in Frameworks */,\n"
        if f"{i['nodemobile_link']} /* NodeMobile.xcframework in Frameworks */," not in text[m.end():m.end()+400]
        else m.group(1),
        text, count=1)

    # Resources phase files (Runner target: 97C146EC...)
    text = re.sub(
        r"(97C146EC1CF9000F007C117D /\* Resources \*/ = \{\n(?:.*\n)*?\t\t\tfiles = \(\n)",
        lambda m: m.group(1) + f"\t\t\t\t{i['bootstrap_build']} /* bootstrap.js in Resources */,\n"
        if f"{i['bootstrap_build']} /* bootstrap.js in Resources */," not in text[m.end():m.end()+400]
        else m.group(1),
        text, count=1)

    # Sources phase files: the Runner one contains AppDelegate.swift
    def add_source(m):
        block = m.group(0)
        line = f"\t\t\t\t{i['noderunner_mm_build']} /* NodeRunner.mm in Sources */,\n"
        if line.strip() in block:
            return block
        return block.replace(
            "74858FAF1ED2DC5600515810 /* AppDelegate.swift in Sources */,\n",
            "74858FAF1ED2DC5600515810 /* AppDelegate.swift in Sources */,\n" + line, 1)
    text = re.sub(
        r"\t\t[0-9A-F]{24} /\* Sources \*/ = \{\n(?:.*\n)*?\t\t\};",
        lambda m: add_source(m) if "AppDelegate.swift in Sources" in m.group(0) else m.group(0),
        text)

    # Build settings for Runner target configs (those with PRODUCT_BUNDLE_IDENTIFIER = com.mmj.catpawShell;)
    def patch_settings(m):
        block = m.group(0)
        if "FRAMEWORK_SEARCH_PATHS" not in block:
            block = block.replace(
                "\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.mmj.catpawShell;\n",
                "\t\t\t\tENABLE_BITCODE = NO;\n"
                "\t\t\t\tFRAMEWORK_SEARCH_PATHS = (\n"
                "\t\t\t\t\t\"$(inherited)\",\n"
                "\t\t\t\t\t\"$(PROJECT_DIR)/Frameworks\",\n"
                "\t\t\t\t);\n"
                "\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = com.mmj.catpawShell;\n", 1)
        return block
    text = re.sub(
        r"\t\t[0-9A-F]{24} /\* (?:Debug|Release|Profile) \*/ = \{\n\t\t\tisa = XCBuildConfiguration;\n(?:.*\n)*?\t\t\};",
        lambda m: patch_settings(m) if "PRODUCT_BUNDLE_IDENTIFIER = com.mmj.catpawShell;" in m.group(0) else m.group(0),
        text)

    PBX.write_text(text)
    print("patched", PBX)


if __name__ == "__main__":
    main()
