package service

import (
	"github.com/IceWhaleTech/CasaOS/model"
)

type CasaService interface {
	// GetCasaosVersion returns the newest published core version (cached). On failure it returns the running
	// version, so the caller sees "no update", together with the reason.
	GetCasaosVersion() (model.Version, error)
}

type casaService struct{}

func (o *casaService) GetCasaosVersion() (model.Version, error) {
	return latestRelease()
}

func NewCasaService() CasaService {
	return &casaService{}
}
