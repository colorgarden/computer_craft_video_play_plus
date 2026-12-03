package httpapi

import (
	"github.com/colorgarden/computer_craft_video_play_plus/server/internal/pack"
)

func jobsTestOptions(input string) pack.Options {
	return pack.Options{
		Input:       input,
		Width:       64,
		Height:      36,
		FPS:         20,
		Format:      "jpg",
		JPEGQuality: 5,
		PixFmt:      "pal8",
		Fit:         "pad",
		WithAudio:   true,
	}
}
