Name:           brw
Version:        1.0
Release:        1
Summary:        Example z/OS dataset package
License:        MIT
BuildArch:      s390x

# The manifest is a normal RPM source file.
Source1:        brw.dataset-manifest.json

# New patched-rpmbuild directive; dataset/member sources live in the manifest.
%zos_dataset_manifest %{SOURCE1}

%description
Example package whose dataset members are declared entirely in the manifest.

%prep

%build

%install
# Source-derived dataset members are snapshotted into the SRPM and staged
# automatically by patched rpmbuild. No cp-ds/%install copy is needed.

%files
# Manifest-sourced member payloads are included in the package file list
# automatically. Ordinary USS files can still be listed here normally.
