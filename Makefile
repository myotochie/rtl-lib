.RECIPEPREFIX = >
IPS := sync_fifo async_fifo uart crc reg_bank irq_ctrl timer_pwm
.PHONY: check structure lint sim mutation
check: structure lint
structure:
> python3 scripts/check_structure.py
lint:
> python3 scripts/lint.py $(IPS)
sim:
> @for ip in $(IPS); do python3 scripts/run_sim.py $$ip || exit 1; done
mutation:
> @for ip in async_fifo uart crc reg_bank irq_ctrl timer_pwm; do python3 scripts/mutation_check.py $$ip || exit 1; done
