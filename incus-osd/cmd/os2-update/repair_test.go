package main

import (
	"path/filepath"
	"strconv"
	"testing"

	"github.com/stretchr/testify/require"
)

func (f *fixture) name(number int, label string) {
	f.t.Helper()
	require.NoError(f.t, command("sfdisk", "--part-label", f.image(), strconv.Itoa(number), label).Run())
}

func (f *fixture) labels() []string {
	f.t.Helper()

	table, err := f.table(f.image())
	require.NoError(f.t, err)

	names := make([]string, 0, 6)
	for _, p := range table[1:7] {
		names = append(names, p.Name)
	}

	return names
}

func (f *fixture) file(name string) string {
	return filepath.Join(f.esp, "ArcaOS_"+name)
}

// The first update renames the labels of both slots one by one, so a power cut can stop it after any of them.
func TestAnInterruptedRenameIsFinishedByTheNextUpdate(t *testing.T) {
	t.Parallel()

	current := "ArcaOS_" + versionA

	for done := range 7 {
		t.Run(strconv.Itoa(done), func(t *testing.T) {
			t.Parallel()

			f := newFixture(t)
			before := f.digests()

			for i, label := range []string{current, current + "-verity", current + "-verity-sig", "_empty", "_empty", "_empty"}[:done] {
				f.name(i+2, label)
			}

			require.NoError(t, f.stage(versionB))
			require.Equal(t, versionB, f.status()["pending"])

			next := "ArcaOS_" + versionB
			require.Equal(t, []string{current, current + "-verity", current + "-verity-sig", next, next + "-verity", next + "-verity-sig"}, f.labels())

			after := f.digests()
			for _, number := range []int{1, 2, 3, 4, 8, 9, 10} {
				require.Equal(t, before[number], after[number], "partition %d", number)
			}
		})
	}
}

// The writer goes by the labels, so it must not start on a disk that kept the old ones.
func TestTheWriterDoesNotStartWithoutItsLabels(t *testing.T) {
	t.Parallel()

	f := newFixture(t)
	before := f.digests()
	f.sfdisk = filepath.Join(f.dir, "sfdisk")
	f.script(f.sfdisk, `case "$*" in *--part-label*) ;; *) exec /usr/sbin/sfdisk "$@" ;; esac`)
	f.refused(kindInternal, f.stage(versionB))
	require.NoFileExists(t, f.calls)
	require.Equal(t, before, f.digests())
	require.Equal(t, []string{versionA + ".efi"}, f.images())
}
