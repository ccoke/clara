package main

import (
	"database/sql"
	"errors"
	"net/http"
	"path"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const webDAVSearchDatesMigration = `
ALTER TABLE webdav_search_entries ADD COLUMN filename_day TEXT NOT NULL DEFAULT '';
ALTER TABLE webdav_search_entries ADD COLUMN media_timestamp INTEGER;
CREATE INDEX webdav_search_entries_filename_day ON webdav_search_entries(source_id, filename_day, path) WHERE directory=0 AND filename_day<>'';
CREATE INDEX webdav_search_entries_media_timestamp ON webdav_search_entries(source_id, media_timestamp) WHERE directory=0 AND filename_day='';
`

var (
	davFilenameDay   = regexp.MustCompile(`(?:^|[^0-9])((?:19|20)[0-9]{2})([-_.]?)([0-9]{2})([-_.]?)([0-9]{2})(?:[0-9]{6})?(?:$|[^0-9])`)
	davFilenameEpoch = regexp.MustCompile(`^([0-9]{13})(?:$|[-_. ])`)
)

func parseDAVSearchDay(date, offset string) (*time.Time, error) {
	if date == "" {
		return nil, nil
	}
	minutes := 0
	if offset != "" {
		value, err := strconv.Atoi(offset)
		if err != nil || value < -14*60 || value > 14*60 {
			return nil, errors.New("时区偏移无效")
		}
		minutes = value
	}
	day, err := time.ParseInLocation(time.DateOnly, date, time.FixedZone("", minutes*60))
	if err != nil || day.Year() == 0 || day.Format(time.DateOnly) != date {
		return nil, errors.New("搜索日期无效")
	}
	return &day, nil
}

// A day in the filename describes the camera's wall-clock date. Numeric Unix
// timestamps and Last-Modified describe an instant, converted during search.
func davMediaDate(name, modified string) (string, sql.NullInt64) {
	stem := strings.TrimSuffix(name, path.Ext(name))
	for _, match := range davFilenameDay.FindAllStringSubmatch(stem, -1) {
		if match[2] != match[4] {
			continue
		}
		date := match[1] + "-" + match[3] + "-" + match[5]
		if _, err := time.Parse(time.DateOnly, date); err == nil {
			return date, sql.NullInt64{}
		}
	}
	if match := davFilenameEpoch.FindStringSubmatch(stem); match != nil {
		milliseconds, err := strconv.ParseInt(match[1], 10, 64)
		if err == nil && milliseconds < 4102444800000 { // Beginning of 2100 UTC.
			return "", sql.NullInt64{Int64: time.UnixMilli(milliseconds).Unix(), Valid: true}
		}
	}
	modified = strings.TrimSpace(modified)
	if date, err := http.ParseTime(modified); err == nil {
		return "", sql.NullInt64{Int64: date.Unix(), Valid: true}
	}
	if date, err := time.Parse(time.RFC3339, modified); err == nil {
		return "", sql.NullInt64{Int64: date.Unix(), Valid: true}
	}
	return "", sql.NullInt64{}
}

// Reuse metadata already captured by the previous search index. Batching
// bounds memory use for large NAS libraries and avoids rescanning the NAS.
func backfillDAVSearchDates(tx *sql.Tx) error {
	type entry struct {
		rowID          int64
		name, modified string
	}
	update, err := tx.Prepare("UPDATE webdav_search_entries SET filename_day=?, media_timestamp=? WHERE rowid=?")
	if err != nil {
		return err
	}
	defer update.Close()
	var after int64
	for {
		rows, err := tx.Query(`
SELECT rowid, name, modified FROM webdav_search_entries
WHERE rowid>? AND directory=0 ORDER BY rowid LIMIT 512`, after)
		if err != nil {
			return err
		}
		batch := make([]entry, 0, 512)
		for rows.Next() {
			var item entry
			if err = rows.Scan(&item.rowID, &item.name, &item.modified); err != nil {
				rows.Close()
				return err
			}
			batch = append(batch, item)
		}
		err = rows.Err()
		rows.Close()
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			return nil
		}
		for _, item := range batch {
			day, timestamp := davMediaDate(item.name, item.modified)
			if day != "" || timestamp.Valid {
				if _, err := update.Exec(day, timestamp, item.rowID); err != nil {
					return err
				}
			}
		}
		after = batch[len(batch)-1].rowID
	}
}
