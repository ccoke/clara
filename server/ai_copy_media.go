package main

import (
	"bytes"
	"context"
	"fmt"
	"image"
	"image/color"
	"image/draw"
	"image/jpeg"
	"math"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

const maxAICopyAttachments = 4
const aiCopyVideoFormats = "mov,matroska,webm,avi,mpeg,mpegts,mpegvideo,flv,asf,ogg"
const aiCopyImageFormats = "jpeg_pipe,png_pipe,webp_pipe,bmp_pipe,gif,tiff_pipe,ico,avif,mov"

func (a *app) aiCopyImages(ctx context.Context, actorID string, ids []string) ([][]byte, error) {
	if len(ids) == 0 {
		return nil, nil
	}
	ctx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()
	var images [][]byte
	for _, id := range ids {
		path, name, err := a.authorizedMediaFile(ctx, id, actorID)
		if err != nil {
			return nil, fmt.Errorf("所选附件不可访问")
		}
		frames, err := aiCopyAttachmentFrames(ctx, path, videoExtensions[strings.ToLower(filepath.Ext(name))])
		if err != nil {
			return nil, fmt.Errorf("无法准备所选附件的画面，请尝试重新选择")
		}
		images = append(images, frames...)
	}
	return images, nil
}

func aiCopyAttachmentFrames(ctx context.Context, path string, video bool) ([][]byte, error) {
	info, err := os.Stat(path)
	if err != nil || !info.Mode().IsRegular() {
		return nil, fmt.Errorf("附件文件不可用")
	}
	formats := aiCopyImageFormats
	offsets := []float64{0}
	if video {
		formats = aiCopyVideoFormats
		data, err := exec.CommandContext(ctx, "ffprobe", "-v", "error",
			"-protocol_whitelist", "file", "-format_whitelist", formats,
			"-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1", path).Output()
		if err == nil {
			duration, _ := strconv.ParseFloat(strings.TrimSpace(string(data)), 64)
			if duration >= 1 && !math.IsInf(duration, 0) {
				offsets = []float64{duration * .1, duration * .5, duration * .85}
			}
		}
	}
	var frames [][]byte
	for _, offset := range offsets {
		args := []string{"-nostdin", "-v", "error", "-protocol_whitelist", "file", "-format_whitelist", formats, "-threads", "1"}
		if offset > 0 {
			args = append(args, "-ss", strconv.FormatFloat(offset, 'f', 3, 64))
		}
		args = append(args, "-i", path, "-map", "0:V:0", "-frames:v", "1", "-vf",
			"scale=768:768:force_original_aspect_ratio=decrease", "-threads", "1", "-q:v", "4", "-c:v", "mjpeg", "-f", "image2pipe", "pipe:1")
		frame, err := exec.CommandContext(ctx, "ffmpeg", args...).Output()
		if err == nil && len(frame) > 0 && len(frame) <= 512*1024 {
			frames = append(frames, frame)
		}
	}
	if len(frames) == 0 || ctx.Err() != nil {
		return nil, fmt.Errorf("附件画面提取失败")
	}
	return frames, nil
}

func aiCopySampleImage() ([]byte, error) {
	sample := image.NewRGBA(image.Rect(0, 0, 128, 128))
	draw.Draw(sample, sample.Bounds(), image.NewUniform(color.RGBA{R: 240, A: 255}), image.Point{}, draw.Src)
	var buffer bytes.Buffer
	err := jpeg.Encode(&buffer, sample, nil)
	return buffer.Bytes(), err
}
