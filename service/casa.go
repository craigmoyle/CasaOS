package service

import (
	"github.com/IceWhaleTech/CasaOS/common"
	"github.com/IceWhaleTech/CasaOS/model"
)

type CasaService interface {
	GetCasaosVersion() model.Version
}

type casaService struct{}

// GetCasaosVersion reports the running version as the "latest" one. This fork has no upstream
// release server (api.casaos.io is gone), so the check makes no outbound request and never offers an update.
func (o *casaService) GetCasaosVersion() model.Version {
	return model.Version{Version: common.VERSION}
}

func NewCasaService() CasaService {
	return &casaService{}
}
