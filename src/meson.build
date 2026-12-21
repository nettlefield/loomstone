# Shared by both builds of winemetal: the gate (src/winemetal/unix/device_gate.c) is part of each.
device_gate_mode = { 'disabled' : '0', 'optional' : '1', 'required' : '2' }[get_option('device_gate')]

subdir('util')
subdir('airconv')

if not dxmt_crossbuild
subdir('nativemetal')
else
subdir('winemetal')
endif

subdir('dxmt')
subdir('dxgi')
subdir('d3d11')
subdir('d3d10')

if get_option('enable_d3d12')
subdir('d3d12')
endif

if get_option('enable_nvapi')
subdir('nvapi')
endif

if get_option('enable_nvngx')
subdir('nvngx')
endif