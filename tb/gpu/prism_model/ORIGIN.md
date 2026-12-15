# Pinned copy of the Prism golden model

`prism/*.py` is a verbatim copy of the shader-toolchain thread's model, repository
`prism-toolchain`, commit `8962660025076572564f2dc363262355908e66d0` ("docs: map an fgl draw onto the
OS /dev/gpu0 ioctls"). It is the authority for the RTL (CLAUDE.md rule 2): `sim.py` run_ref is the
bit-exact reference, `isa.py` the opcode source (`scripts/gen_prism_isa_pkg.py` generates
`rtl/pkg/prism_isa_pkg.sv` from it), `export.py` load_vector / check_final read the vectors.

Do not edit these files here. A model change happens in the toolchain repository first, then this
copy and `tb/gpu/vectors/` are refreshed together as a reviewed change.

`tb/gpu/vectors/*.json` are the 15 files of `rtl-vectors.tgz` from the same thread
(`/mnt/project-files/ferrite/gpu-toolchain/rtl-vectors.tgz`, unpacked unchanged): int8 matmul with
SMEM + BAR, conv3x3 with divergence, and every launch of the 24x16 demo frame (clear, then vertex,
setup, bin, raster+fragment for three draws).
