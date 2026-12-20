# Journal
## 2026-12-20

Scope: 
- first operational version of `rock-arch-image-builder` module

Status:
Varcache location is settled.
- module has config template files required for image build
- first step is generating var cache from module's declared variables: defaults and template
- second step is running image builder script to generate image in module's output folder

Decisions:
- module using varcache 
- 
- first version 

Current state
- module can be configured in varcache
- module can run solely from varcache to build image file

Next steps:
- finish module install

Draft future modules 