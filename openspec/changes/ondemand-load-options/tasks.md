# Tasks — ondemand-load-options

- [x] Factor the fit rule into `_tll_need_mib` (images/inference/lemonade-lane.sh); `_tll_fit_filter` calls it
- [x] `tillandsias_lemonade_ondemand_options`, run once at preload after the CUDA residency
- [x] scripts/lua/test-inference-lemonade-ondemand-options.lua (11 arms; 9 red on trunk) and its litmus
- [ ] Live on lenovinha after release: an on-demand load of a non-resident model carries the saved options
