package tasks

import (
	"context"
	"core/app/services"
	"core/common/log"
	"github.com/gogf/gf/os/gcron"
)

func RegisterAcquisitionTasks() {
	_, err := gcron.AddSingleton("*/3 * * * * *", func() {
		if err := services.ProcessAcquisitionJobs(context.Background(), 2); err != nil {
			log.Sugar.Errorw("acquisition worker failed", "err", err)
		}
	}, "CrmAcquisitionJobs")
	if err != nil {
		log.Sugar.Errorw("register acquisition worker failed", "err", err)
	}
}
