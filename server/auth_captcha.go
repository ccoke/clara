package main

import (
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"image"
	"image/color"
	"image/png"
	"math"
	"math/big"
	mathrand "math/rand/v2"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const captchaTTL = time.Minute
const captchaTokenTTL = 2 * time.Minute

type captchaChallenge struct {
	targetX  int
	expires  time.Time
	clientIP string
	purpose  string
}
type captchaToken struct {
	purpose  string
	expires  time.Time
	clientIP string
}
type captchaRate struct {
	count   int
	expires time.Time
}

func (a *app) captcha(w http.ResponseWriter, r *http.Request) {
	if !a.captchaRequired {
		jsonOut(w, http.StatusNotFound, map[string]string{"error": "验证码服务未启用"})
		return
	}
	purpose := r.URL.Query().Get("purpose")
	if purpose != "login" {
		jsonOut(w, http.StatusBadRequest, map[string]string{"error": "验证码用途无效"})
		return
	}
	if !a.allowCaptchaRequest(a.loginSource(r).addressKey(), "challenge", 30) {
		jsonOut(w, http.StatusTooManyRequests, map[string]string{"error": "验证码请求过多，请稍后重试"})
		return
	}
	width, height := 280, 155
	if v, err := strconv.Atoi(r.URL.Query().Get("width")); err == nil && v >= 180 && v <= 360 {
		width = v
	}
	if v, err := strconv.Atoi(r.URL.Query().Get("height")); err == nil && v >= 120 && v <= 220 {
		height = v
	}
	piece := 48
	if r.URL.Query().Get("sliderWidth") == "42" && r.URL.Query().Get("sliderHeight") == "42" {
		piece = 42
	}
	if width <= piece*2+36 || height <= piece+24 {
		jsonOut(w, 400, map[string]string{"error": "验证码尺寸无效"})
		return
	}
	firstX, lastX := piece+18, width-piece-20
	target, err := rand.Int(rand.Reader, big.NewInt(int64(lastX-firstX+1)))
	if err != nil {
		jsonOut(w, 500, nil)
		return
	}
	targetX := firstX + int(target.Int64())
	idBytes := make([]byte, 16)
	if _, err = rand.Read(idBytes); err != nil {
		jsonOut(w, 500, nil)
		return
	}
	id := hex.EncodeToString(idBytes)
	now := time.Now()
	a.captchaMu.Lock()
	if a.captchas == nil {
		a.captchas = map[string]captchaChallenge{}
	}
	if a.captchaTokens == nil {
		a.captchaTokens = map[string]captchaToken{}
	}
	a.pruneCaptchaLocked(now)
	if len(a.captchas) >= 2000 {
		a.captchaMu.Unlock()
		jsonOut(w, http.StatusServiceUnavailable, map[string]string{"error": "验证码服务繁忙，请稍后重试"})
		return
	}
	a.captchas[id] = captchaChallenge{targetX: targetX, expires: now.Add(captchaTTL), clientIP: a.loginSource(r).addressKey(), purpose: purpose}
	a.captchaMu.Unlock()
	bg, pieceImage, y, err := sliderImages(width, height, piece, targetX)
	if err != nil {
		a.captchaMu.Lock()
		delete(a.captchas, id)
		a.captchaMu.Unlock()
		jsonOut(w, 500, nil)
		return
	}
	jsonOut(w, 200, map[string]any{"success": true, "data": map[string]any{"captchaId": id, "type": "slider", "bgImage": "data:image/png;base64," + base64.StdEncoding.EncodeToString(bg), "sliderImage": "data:image/png;base64," + base64.StdEncoding.EncodeToString(pieceImage), "sliderY": y, "width": width, "height": height}})
}

func (a *app) verifyCaptcha(w http.ResponseWriter, r *http.Request) {
	if !a.allowCaptchaRequest(a.loginSource(r).addressKey(), "verify", 60) {
		jsonOut(w, http.StatusTooManyRequests, map[string]string{"error": "验证码尝试过多，请稍后重试"})
		return
	}
	var in struct {
		CaptchaID, Type, Purpose string
		Target                   []float64
	}
	if !body(r, &in) || in.Type != "slider" || in.Purpose != "login" || in.CaptchaID == "" || len(in.Target) != 1 {
		jsonOut(w, 200, map[string]any{"success": false, "message": "验证码无效，请刷新后重试"})
		return
	}
	now := time.Now()
	a.captchaMu.Lock()
	defer a.captchaMu.Unlock()
	a.pruneCaptchaLocked(now)
	challenge, ok := a.captchas[in.CaptchaID]
	delete(a.captchas, in.CaptchaID)
	if !ok || now.After(challenge.expires) || challenge.clientIP != a.loginSource(r).addressKey() || challenge.purpose != in.Purpose || abs(float64(challenge.targetX)-in.Target[0]) > 5 {
		jsonOut(w, 200, map[string]any{"success": false, "message": "验证未通过，请重试"})
		return
	}
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		jsonOut(w, 500, nil)
		return
	}
	token := hex.EncodeToString(b)
	if len(a.captchaTokens) >= 2000 {
		jsonOut(w, http.StatusServiceUnavailable, map[string]string{"error": "验证码服务繁忙，请稍后重试"})
		return
	}
	a.captchaTokens[token] = captchaToken{purpose: in.Purpose, expires: now.Add(captchaTokenTTL), clientIP: a.loginSource(r).addressKey()}
	jsonOut(w, 200, map[string]any{"success": true, "message": "验证成功", "data": map[string]any{"authToken": token}})
}

func (a *app) consumeCaptchaToken(token, purpose string, r *http.Request) bool {
	if token == "" {
		return false
	}
	now := time.Now()
	a.captchaMu.Lock()
	defer a.captchaMu.Unlock()
	a.pruneCaptchaLocked(now)
	value, ok := a.captchaTokens[token]
	delete(a.captchaTokens, token)
	return ok && value.purpose == purpose && value.clientIP == a.loginSource(r).addressKey() && now.Before(value.expires)
}
func (a *app) pruneCaptchaLocked(now time.Time) {
	for id, v := range a.captchas {
		if !now.Before(v.expires) {
			delete(a.captchas, id)
		}
	}
	for id, v := range a.captchaTokens {
		if !now.Before(v.expires) {
			delete(a.captchaTokens, id)
		}
	}
}

func (a *app) allowCaptchaRequest(ip, kind string, limit int) bool {
	now := time.Now()
	a.captchaMu.Lock()
	defer a.captchaMu.Unlock()
	if a.captchaRates == nil {
		a.captchaRates = make(map[string]captchaRate)
	}
	for key, rate := range a.captchaRates {
		if !now.Before(rate.expires) {
			delete(a.captchaRates, key)
		}
	}
	key := ip + ":" + kind
	rate, exists := a.captchaRates[key]
	if !exists {
		if len(a.captchaRates) >= 10000 {
			return false
		}
		rate = captchaRate{expires: now.Add(time.Minute)}
	}
	if rate.count >= limit {
		return false
	}
	rate.count++
	a.captchaRates[key] = rate
	return true
}
func abs(v float64) float64 {
	if v < 0 {
		return -v
	}
	return v
}

func sliderImages(width, height, piece, targetX int) ([]byte, []byte, int, error) {
	bg := image.NewRGBA(image.Rect(0, 0, width, height))
	var seed [32]byte
	if _, err := rand.Read(seed[:]); err != nil {
		return nil, nil, 0, err
	}
	random := mathrand.New(mathrand.NewChaCha8(seed))
	drawCaptchaBackground(bg, random)
	y := height/2 - piece/2
	pieceImg := image.NewRGBA(image.Rect(0, 0, piece, piece))
	for py := 0; py < piece; py++ {
		for px := 0; px < piece; px++ {
			border := px < 2 || py < 2 || px >= piece-2 || py >= piece-2
			if border {
				pieceImg.SetRGBA(px, py, color.RGBA{R: 35, G: 35, B: 55, A: 255})
			} else {
				pieceImg.SetRGBA(px, py, mixCaptchaColor(bg.RGBAAt(targetX+px, y+py), color.RGBA{R: 255, G: 250, B: 242, A: 255}, 0.52))
			}
		}
	}
	// Mark the destination slot after extracting the piece so the user can see
	// where it belongs. Keep a bright border and translucent-looking fill while
	// retaining the original image colors around it.
	for py := 0; py < piece; py++ {
		for px := 0; px < piece; px++ {
			if px < 2 || py < 2 || px >= piece-2 || py >= piece-2 {
				bg.Set(targetX+px, y+py, color.RGBA{R: 252, G: 248, B: 241, A: 255})
			} else {
				blendCaptchaPixel(bg, targetX+px, y+py, color.RGBA{R: 27, G: 24, B: 40, A: 255}, 0.36)
			}
		}
	}
	var b1, b2 strings.Builder
	_ = png.Encode(&builderWriter{&b1}, bg)
	_ = png.Encode(&builderWriter{&b2}, pieceImg)
	return []byte(b1.String()), []byte(b2.String()), y, nil
}

var captchaPalettes = [][4]color.RGBA{
	{{30, 49, 99, 255}, {100, 91, 179, 255}, {244, 152, 171, 255}, {255, 221, 157, 255}},
	{{16, 67, 77, 255}, {63, 158, 159, 255}, {176, 216, 169, 255}, {255, 211, 143, 255}},
	{{67, 40, 72, 255}, {180, 82, 117, 255}, {236, 155, 127, 255}, {245, 207, 161, 255}},
	{{31, 61, 103, 255}, {61, 125, 183, 255}, {147, 191, 227, 255}, {245, 190, 147, 255}},
}

func drawCaptchaBackground(bg *image.RGBA, random *mathrand.Rand) {
	width, height := bg.Bounds().Dx(), bg.Bounds().Dy()
	palette := captchaPalettes[random.IntN(len(captchaPalettes))]
	angle := random.Float64() * 2 * math.Pi
	dx, dy := math.Cos(angle), math.Sin(angle)
	glowX, glowY := random.IntN(width), random.IntN(height)
	gridStep := 14 + random.IntN(10)
	verticalGrid := random.IntN(2) == 0
	for y := 0; y < height; y++ {
		for x := 0; x < width; x++ {
			t := 0.5 + 0.48*((2*float64(x)/float64(width)-1)*dx+(2*float64(y)/float64(height)-1)*dy)/(math.Abs(dx)+math.Abs(dy))
			base := mixCaptchaColor(palette[0], palette[1], t*2)
			if t >= 0.5 {
				base = mixCaptchaColor(palette[1], palette[2], (t-0.5)*2)
			}
			distance := math.Hypot(float64(x-glowX)/float64(width), float64(y-glowY)/float64(height))
			bg.SetRGBA(x, y, mixCaptchaColor(base, palette[3], max(0, 0.35-distance*0.5)))
			if (verticalGrid && x%gridStep == 0) || (!verticalGrid && y%gridStep == 0) {
				blendCaptchaPixel(bg, x, y, palette[3], 0.15)
			}
		}
	}
	for range 22 {
		x, y, radius := random.IntN(width), random.IntN(height), 3+random.IntN(15)
		tint := palette[random.IntN(len(palette))]
		opacity := 0.15 + random.Float64()*0.35
		for py := y - radius; py <= y+radius; py++ {
			for px := x - radius; px <= x+radius; px++ {
				if (px-x)*(px-x)+(py-y)*(py-y) <= radius*radius {
					blendCaptchaPixel(bg, px, py, tint, opacity)
				}
			}
		}
	}
	for range 8 {
		start, control, end := random.IntN(height), random.IntN(height), random.IntN(height)
		tint := palette[random.IntN(len(palette))]
		for x := 0; x < width; x++ {
			t := float64(x) / float64(width-1)
			y := int((1-t)*(1-t)*float64(start) + 2*t*(1-t)*float64(control) + t*t*float64(end))
			blendCaptchaPixel(bg, x, y, tint, 0.45)
			blendCaptchaPixel(bg, x, y+1, tint, 0.25)
		}
	}
}

func blendCaptchaPixel(bg *image.RGBA, x, y int, tint color.RGBA, opacity float64) {
	if image.Pt(x, y).In(bg.Bounds()) {
		bg.SetRGBA(x, y, mixCaptchaColor(bg.RGBAAt(x, y), tint, opacity))
	}
}

func mixCaptchaColor(from, to color.RGBA, amount float64) color.RGBA {
	amount = min(1, max(0, amount))
	mix := func(a, b uint8) uint8 { return uint8(float64(a)*(1-amount) + float64(b)*amount) }
	return color.RGBA{R: mix(from.R, to.R), G: mix(from.G, to.G), B: mix(from.B, to.B), A: 255}
}

type builderWriter struct{ s *strings.Builder }

func (w *builderWriter) Write(p []byte) (int, error) { return w.s.Write(p) }
