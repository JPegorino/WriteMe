#!/usr/bin/env perl
use strict;
use warnings;

use Getopt::Long;
use File::Find;
use File::Path qw(make_path);
use File::Copy qw(move);
use File::Basename qw(basename dirname);
use Cwd qw(abs_path);
use Text::ParseWords qw(parse_line);
use POSIX qw(strftime);

# -----------------------------
# Options / positional argument
# -----------------------------

my $dry_run  = 0;
my $quiet    = 0;
my $help     = 0;
my $organise = 0;

my $ext_collapse_threshold = 16;

GetOptions(
	"dry-run"  => \$dry_run,
	"quiet"    => \$quiet,
	"organise" => \$organise,
	"help"     => \$help,
) or die "Error parsing options\n";

if ($help) {
	print_usage();
	exit 0;
}

my $dir = shift @ARGV;

if (!defined $dir || $dir eq "") {
	die "Error: project directory is required.\n\nRun with --help for usage.\n";
}

$dir = abs_path($dir) or die "Cannot resolve directory path: $dir\n";
-d $dir or die "Not a directory: $dir\n";

my $README_HTML  = "README.html";
my $INFO_CSV     = "README_info.csv";
my $OLD_INFO_CSV = "README_file_comments.csv";
my $IGNORE_FILE  = ".readmeignore";

my $UPDATE_LOG   = "data_records/errout/updating_README.log";

# Always-created standard dirs
my @standard_dirs = qw(
	raw_data
	data_records
	temporary
);

# Fuzzy-matched, but not automatically created unless needed/organised
my @optional_dirs = qw(
	figures
	scripts
	protocols
	manuscript
);

# legacy is treated specially: if top-level legacy exists, move to temporary/legacy
my @special_dirs = qw(
	legacy
);

my %is_standard = map { $_ => 1 } (@standard_dirs, @optional_dirs, @special_dirs);

my $uun = get_user();

log_msg("Project directory: $dir");
log_msg("Dry run: " . ($dry_run ? "yes" : "no"));
log_msg("Organise: " . ($organise ? "yes" : "no"));
log_msg("User: $uun");

chdir $dir or die "Cannot chdir to $dir: $!\n";

# -----------------------------
# Main workflow
# -----------------------------

ensure_ignore_file();
my @ignore_patterns = read_ignore_patterns();

migrate_old_csv_name();

ensure_dirs_with_fuzzy_matching(\@standard_dirs, 1);
ensure_dirs_with_fuzzy_matching(\@optional_dirs, 0);
ensure_dirs_with_fuzzy_matching(\@special_dirs, 0);

move_legacy_into_temporary();
ensure_raw_data_info_file();

move_direct_children_conservatively();

organise_unknown_top_level_dirs() if $organise;

my %old_info = read_info_csv();
my %tree     = scan_project_tree(\@ignore_patterns);
my %new_info = reconcile_info(\%tree, \%old_info);

write_info_csv(\%tree, \%new_info);
write_readme_html(\%tree, \%new_info, \@ignore_patterns);

log_msg("Done.");

# -----------------------------
# Usage
# -----------------------------

sub print_usage {
	print <<"EOF";
Usage:
  perl project_readme.pl [options] /path/to/project_directory

Options:
  --dry-run   Report planned changes but do not create/move/write files.
  --quiet     Reduce output.
  --organise  Interactively organise unknown top-level directories.
  --help      Show this message.

EOF
}

# -----------------------------
# Logging
# -----------------------------

sub log_msg {
	my ($msg) = @_;
	return if $quiet;
	print "[INFO] $msg\n";
}

sub warn_msg {
	my ($msg) = @_;
	print STDERR "[WARN] $msg\n";
}

sub action_msg {
	my ($msg) = @_;
	return if $quiet;
	print "[ACTION] $msg\n";
}

# -----------------------------
# Update log
# -----------------------------

sub append_update_log {
	my ($message) = @_;

	action_msg("Append update record to $UPDATE_LOG");
	return if $dry_run;

	make_path(dirname($UPDATE_LOG)) unless -d dirname($UPDATE_LOG);

	my $needs_header = !-e $UPDATE_LOG;

	open my $fh, ">>", $UPDATE_LOG or die "Cannot write $UPDATE_LOG: $!\n";

	print $fh "\n" if !$needs_header;
	print $fh "### README update: " . timestamp() . " ###\n";
	print $fh $message;
	print $fh "\n";

	close $fh;
}

# -----------------------------
# Ignore file
# -----------------------------

sub ensure_ignore_file {
	my @default = (
		"# Files/directories ignored by project_readme.pl",
		"# Simple gitignore-like matching. One pattern per line.",
		"",
		"# Ignore all hidden files/directories, anywhere in the tree",
		".*",
		"",
		".git/",
		".snakemake/",
		"work/",
		"__pycache__/",
		"*.tmp",
		"*.temp",
		"*.swp",
		"*.swo",
		".DS_Store",
		"Thumbs.db",
		"",
	);

	if (!-e $IGNORE_FILE) {
		action_msg("Create $IGNORE_FILE");
		return if $dry_run;

		open my $fh, ">", $IGNORE_FILE or die "Cannot write $IGNORE_FILE: $!\n";
		print $fh join("\n", @default);
		close $fh;
		return;
	}

	my @lines;
	open my $fh, "<", $IGNORE_FILE or die "Cannot read $IGNORE_FILE: $!\n";
	@lines = <$fh>;
	close $fh;

	my $has_hidden_rule = 0;
	for my $l (@lines) {
		chomp $l;
		$l =~ s/\r$//;
		$l =~ s/^\s+|\s+$//g;
		next if $l =~ /^#/;
		$has_hidden_rule = 1 if $l eq ".*";
	}

	if (!$has_hidden_rule) {
		action_msg("Add '.*' to $IGNORE_FILE");
		return if $dry_run;

		open my $out, ">>", $IGNORE_FILE or die "Cannot append to $IGNORE_FILE: $!\n";
		print $out "\n# Ignore all hidden files/directories, anywhere in the tree\n.*\n";
		close $out;
	} else {
		log_msg("$IGNORE_FILE already contains hidden-file ignore rule (.*).");
	}
}

sub read_ignore_patterns {
	return () unless -e $IGNORE_FILE;

	open my $fh, "<", $IGNORE_FILE or die "Cannot read $IGNORE_FILE: $!\n";
	my @patterns;

	while (my $line = <$fh>) {
		chomp $line;
		$line =~ s/\r$//;
		$line =~ s/^\s+|\s+$//g;
		next if $line eq "";
		next if $line =~ /^#/;
		push @patterns, $line;
	}

	close $fh;
	return @patterns;
}

sub is_ignored {
	my ($rel, $patterns_ref) = @_;
	my @patterns = @$patterns_ref;

	$rel =~ s#^\./##;
	return 0 if $rel eq "";

	my $base = basename($rel);

	for my $pat (@patterns) {
		my $dir_pat = ($pat =~ s#/$##);

		if ($dir_pat) {
			return 1 if $rel eq $pat;
			return 1 if index($rel, "$pat/") == 0;
			next;
		}

		if ($pat =~ /\*/) {
			my $regex = quotemeta($pat);
			$regex =~ s/\\\*/.*/g;
			return 1 if $rel  =~ /^$regex$/;
			return 1 if $base =~ /^$regex$/;
		} else {
			return 1 if $rel eq $pat;
			return 1 if $base eq $pat;
		}
	}

	return 0;
}

# -----------------------------
# CSV rename migration
# -----------------------------

sub migrate_old_csv_name {
	return if -e $INFO_CSV;
	return unless -e $OLD_INFO_CSV;

	action_msg("Migrate $OLD_INFO_CSV -> $INFO_CSV");
	return if $dry_run;

	rename $OLD_INFO_CSV, $INFO_CSV
		or warn_msg("Could not rename $OLD_INFO_CSV to $INFO_CSV: $!");
}

# -----------------------------
# Metadata rows in README_info.csv
# -----------------------------

sub metadata_keys {
	return (
		"__META__/project_description",
		"__META__/collaborator_information",
		"__META__/project_date",
		"__META__/project_lead",
		"__META__/readme_last_updated",
		"__META__/analysis_notes",
		"__META__/reproducibility_notes",
	);
}

sub default_metadata_value {
	my ($key) = @_;

	my %defaults = (
		"__META__/project_description"      => project_description_default(),
		"__META__/collaborator_information" => "None",
		"__META__/project_date"             => project_dir_date(),
		"__META__/project_lead"             => $uun,
		"__META__/readme_last_updated"      => today(),
		"__META__/analysis_notes"           => "",
		"__META__/reproducibility_notes"    => "",
	);

	return $defaults{$key} // "";
}

# -----------------------------
# Directory creation / fuzzy matching
# -----------------------------

sub ensure_dirs_with_fuzzy_matching {
	my ($targets_ref, $create_missing) = @_;
	my @targets = @$targets_ref;

	opendir my $dh, "." or die "Cannot read project directory: $!\n";
	my @children = grep { $_ ne "." && $_ ne ".." && -d $_ } readdir $dh;
	closedir $dh;

	for my $target (@targets) {
		next if -d $target;

		my @matches;

		# Exact case-insensitive match first
		for my $child (@children) {
			next if $is_standard{lc($child)} && lc($child) ne lc($target);
			if (lc($child) eq lc($target)) {
				push @matches, $child;
			}
		}

		# Then one-edit fuzzy match
		if (!@matches) {
			for my $child (@children) {
				next if $is_standard{lc($child)};
				if (levenshtein_distance(lc($child), lc($target)) <= 1) {
					push @matches, $child;
				}
			}
		}

		if (@matches == 1) {
			my $from = $matches[0];
			action_msg("Rename near-match directory '$from' -> '$target'");
			rename $from, $target unless $dry_run;
		}
		elsif (@matches > 1) {
			warn_msg("Multiple near matches for $target: @matches ; not renaming.");
			if ($create_missing) {
				action_msg("Create missing directory $target");
				make_path($target) unless $dry_run;
			}
		}
		elsif ($create_missing) {
			action_msg("Create missing directory $target");
			make_path($target) unless $dry_run;
		}
	}
}

sub levenshtein_distance {
	my ($s, $t) = @_;

	my @s = split //, $s;
	my @t = split //, $t;

	my @d;
	$d[$_][0] = $_ for 0 .. @s;
	$d[0][$_] = $_ for 0 .. @t;

	for my $i (1 .. @s) {
		for my $j (1 .. @t) {
			my $cost = ($s[$i-1] eq $t[$j-1]) ? 0 : 1;
			my $del  = $d[$i-1][$j] + 1;
			my $ins  = $d[$i][$j-1] + 1;
			my $sub  = $d[$i-1][$j-1] + $cost;
			$d[$i][$j] = min($del, $ins, $sub);
		}
	}

	return $d[@s][@t];
}

sub min {
	my ($a, $b, $c) = @_;
	return ($a < $b ? ($a < $c ? $a : $c) : ($b < $c ? $b : $c));
}

# -----------------------------
# Special directory handling
# -----------------------------

sub move_legacy_into_temporary {
	return unless -d "legacy";
	return if -e "temporary/legacy";

	action_msg("Move top-level legacy -> temporary/legacy");
	move("legacy", "temporary/legacy") unless $dry_run;
}

sub ensure_raw_data_info_file {
	return unless -d "raw_data";

	my $file = "raw_data/info.txt";
	return if -e $file;

	action_msg("Create $file");
	return if $dry_run;

	open my $fh, ">", $file or die "Cannot write $file: $!\n";
	close $fh;
}

# -----------------------------
# Conservative moves
# -----------------------------

sub move_direct_children_conservatively {
	opendir my $dh, "." or die "Cannot read project directory: $!\n";
	my @children = grep { $_ ne "." && $_ ne ".." } readdir $dh;
	closedir $dh;

	for my $child (@children) {
		next if $child eq $README_HTML;
		next if $child eq $INFO_CSV;
		next if $child eq $OLD_INFO_CSV;
		next if $child eq $IGNORE_FILE;
		next if $child =~ /^\./;
		next if $is_standard{lc($child)};

		my ($target_dir, $dest) = classify_direct_child($child);
		next unless defined $target_dir;

		if (!-d $target_dir) {
			action_msg("Create missing directory $target_dir");
			make_path($target_dir) unless $dry_run;
		}

		if (-e $dest) {
			warn_msg("Destination exists; not moving: $child -> $dest");
			next;
		}

		action_msg("Move '$child' -> '$dest'");
		move($child, $dest) unless $dry_run;
	}
}

sub classify_direct_child {
	my ($child) = @_;
	my $lc = lc($child);

	if (-f $child && $lc =~ /\.(r|sh|pl|py|awk|sed)$/) {
		return ("scripts", "scripts/$child");
	}

	if (-f $child && $lc =~ /\.log$/) {
		return ("data_records/errout", "data_records/errout/$child");
	}

	return (undef, undef);
}

# -----------------------------
# Interactive organising
# -----------------------------

sub organise_unknown_top_level_dirs {
	opendir my $dh, "." or die "Cannot read project directory: $!\n";
	my @children = grep { $_ ne "." && $_ ne ".." && -d $_ } readdir $dh;
	closedir $dh;

	my @unknown = grep {
		my $x = $_;
		$x !~ /^\./ && !$is_standard{lc($x)}
	} @children;

	return unless @unknown;

	log_msg("Organise mode: choose location for top-level directories: @unknown");

	my %choice_to_dir = (
		t => "temporary",
		r => "raw_data",
		d => "data_records",
		m => "manuscript",
		f => "figures",
		p => "protocols",
		l => "temporary/legacy",
		s => "scripts",
		n => undef,
	);

	for my $ud (@unknown) {
		print STDERR "\nOrganise directory: $ud\n";
		print STDERR "Move to: [t]emporary, [r]aw_data, [d]ata_records, [m]anuscript, [f]igures, [p]rotocols, [l]egacy, [s]cripts, or [n]o move: ";

		my $ans = <STDIN>;
		chomp $ans;
		$ans = lc($ans);
		$ans = "n" if $ans eq "";

		if (!exists $choice_to_dir{$ans}) {
			warn_msg("Invalid selection '$ans'; skipping $ud");
			next;
		}

		my $dest_top = $choice_to_dir{$ans};
		next unless defined $dest_top;

		if (!-d $dest_top) {
			action_msg("Create missing directory $dest_top");
			make_path($dest_top) unless $dry_run;
		}

		my $dest = "$dest_top/$ud";

		if (-e $dest) {
			warn_msg("Destination exists; not moving: $ud -> $dest");
			next;
		}

		action_msg("Move '$ud' -> '$dest'");
		move($ud, $dest) unless $dry_run;
	}
}

# -----------------------------
# Scan tree
# -----------------------------

sub scan_project_tree {
	my ($ignore_ref) = @_;
	my %tree;

	find({
		wanted => sub {
			my $path = $File::Find::name;
			$path =~ s#^\./##;
			return if $path eq ".";

			my $base = basename($path);

			if ($base =~ /^\./) {
				$File::Find::prune = 1 if -d $path;
				return;
			}

			if (is_ignored($path, $ignore_ref)) {
				$File::Find::prune = 1 if -d $path;
				return;
			}

			$tree{$path} = {
				is_dir => -d $path ? 1 : 0,
			};
		},
		no_chdir => 1,
	}, ".");

	return %tree;
}

# -----------------------------
# CSV read/write
# -----------------------------

sub read_info_csv {
	my %info;
	return %info unless -e $INFO_CSV;

	open my $fh, "<", $INFO_CSV or die "Cannot read $INFO_CSV: $!\n";

	my $header = <$fh>;

	while (my $line = <$fh>) {
		chomp $line;
		$line =~ s/\r$//;
		next if $line =~ /^\s*$/;

		my @fields = parse_line(',', 0, $line);
		next unless @fields >= 1;

		my $path    = defined $fields[0] ? $fields[0] : "";
		my $comment = defined $fields[1] ? $fields[1] : "";

		$path =~ s#^\./##;
		$info{$path} = $comment;
	}

	close $fh;
	return %info;
}

sub write_info_csv {
	my ($tree_ref, $info_ref) = @_;
	my %tree = %$tree_ref;
	my %info = %$info_ref;

	action_msg("Write/update $INFO_CSV");
	return if $dry_run;

	open my $fh, ">", $INFO_CSV or die "Cannot write $INFO_CSV: $!\n";
	print $fh csv_line("path", "comment");

	for my $key (metadata_keys()) {
		my $value = exists $info{$key} ? $info{$key} : default_metadata_value($key);
		print $fh csv_line($key, $value);
	}

	for my $path (sort path_sort keys %tree) {
		my $comment = exists $info{$path} ? $info{$path} : "";

		if ($path eq $README_HTML && $comment eq "") {
			$comment = "This README.";
		}

		if ($path eq $INFO_CSV && $comment eq "") {
			$comment = "Editable comments table for this README file";
		}

		if ($path eq "raw_data/info.txt" && $comment eq "") {
			$comment = "a text file listing the paths to external raw data files and directories:";
		}

		print $fh csv_line($path, $comment);
	}

	close $fh;
}

sub csv_line {
	my @fields = @_;
	return join(",", map { csv_escape($_) } @fields) . "\n";
}

sub csv_escape {
	my ($x) = @_;
	$x = "" unless defined $x;
	$x =~ s/"/""/g;
	return qq("$x");
}

# -----------------------------
# Reconcile comments
# -----------------------------

sub reconcile_info {
	my ($tree_ref, $old_ref) = @_;

	my %tree = %$tree_ref;
	my %old  = %$old_ref;
	my %new;

	for my $key (metadata_keys()) {
		$new{$key} = exists $old{$key} ? $old{$key} : default_metadata_value($key);
	}

	for my $path (keys %tree) {
		$new{$path} = exists $old{$path} ? $old{$path} : "";
	}

	my %base_to_new;
	for my $path (keys %tree) {
		push @{ $base_to_new{basename($path)} }, $path;
	}

	my @missing_old = grep {
		!exists $tree{$_}
		&& $_ !~ /^__META__\//
		&& (($old{$_} // "") ne "")
	} keys %old;

	my %base_to_missing_old;
	for my $old_path (@missing_old) {
		push @{ $base_to_missing_old{basename($old_path)} }, $old_path;
	}

	my @unmapped_log_lines;

	for my $old_path (@missing_old) {
		my $comment = $old{$old_path};
		my $base = basename($old_path);

		my @new_candidates = @{ $base_to_new{$base} || [] };
		my @old_candidates = @{ $base_to_missing_old{$base} || [] };

		if (@new_candidates == 1 && @old_candidates == 1) {
			my $new_path = $new_candidates[0];

			if (($new{$new_path} // "") eq "") {
				$new{$new_path} = $comment;
				log_msg("Mapped old comment by unique basename: '$old_path' -> '$new_path'");
				next;
			}
		}

		push @unmapped_log_lines, csv_line($old_path, $comment);
	}

	if (@unmapped_log_lines) {
		my $msg = "The following non-blank README_info.csv comments referred to paths that were no longer found and could not be confidently mapped:\n";
		$msg .= csv_line("old_path", "comment");
		$msg .= join("", @unmapped_log_lines);
		append_update_log($msg);
	}

	return %new;
}

# -----------------------------
# Extension collapsing
# -----------------------------

sub file_extension_group {
	my ($fname) = @_;
	return "" if $fname !~ /\./;

	if ($fname =~ /(\.[A-Za-z0-9]+)\.(gz|bz2|xz|zip)$/i) {
		return lc("$1.$2");
	}

	if ($fname =~ /(\.[A-Za-z0-9]+)$/) {
		return lc($1);
	}

	return "";
}

sub should_collapse_extension_group {
	my ($items_ref, $info_ref) = @_;

	my @items = @$items_ref;
	my %info = %$info_ref;

	return 0 if @items < $ext_collapse_threshold;

	my %nonblank_comments;

	for my $it (@items) {
		my $comment = $info{$it->{full}} // "";
		next if $comment eq "";
		$nonblank_comments{$comment} = 1;
	}

	return scalar(keys %nonblank_comments) <= 1;
}

sub collapsed_comment {
	my ($items_ref, $info_ref) = @_;

	my @items = @$items_ref;
	my %info = %$info_ref;

	my %nonblank_comments;

	for my $it (@items) {
		my $comment = $info{$it->{full}} // "";
		next if $comment eq "";
		$nonblank_comments{$comment} = 1;
	}

	my @comments = keys %nonblank_comments;
	return @comments ? $comments[0] : "";
}

# -----------------------------
# Sizes
# -----------------------------

sub dir_size_bytes {
	my ($path, $ignore_ref) = @_;
	my $size = 0;

	if (-f $path) {
		return -s $path;
	}

	return 0 unless -d $path;

	find({
		wanted => sub {
			my $p = $File::Find::name;
			$p =~ s#^\./##;
			return if $p eq ".";

			my $base = basename($p);

			if ($base =~ /^\./) {
				$File::Find::prune = 1 if -d $p;
				return;
			}

			if (is_ignored($p, $ignore_ref || [])) {
				$File::Find::prune = 1 if -d $p;
				return;
			}

			$size += -s $p if -f $p;
		},
		no_chdir => 1,
	}, $path);

	return $size;
}

sub human_size {
	my ($bytes) = @_;
	$bytes ||= 0;

	my @units = qw(B K M G T P);
	my $i = 0;

	while ($bytes >= 1024 && $i < @units - 1) {
		$bytes /= 1024;
		$i++;
	}

	return $i == 0 ? sprintf("%d%s", $bytes, $units[$i]) : sprintf("%.2f%s", $bytes, $units[$i]);
}

# -----------------------------
# HTML generation
# -----------------------------

sub write_readme_html {
	my ($tree_ref, $info_ref, $ignore_ref) = @_;

	my %tree = %$tree_ref;
	my %info = %$info_ref;

	action_msg("Write/update $README_HTML");
	return if $dry_run;

	my $project_title = prettify_dirname($dir) . " Project README";
	my $date = today();
	my $total_size = human_size(dir_size_bytes(".", $ignore_ref));

	my %top_size;
	for my $d (@standard_dirs, @optional_dirs, "temporary/legacy") {
		next unless -d $d;
		$top_size{$d} = human_size(dir_size_bytes($d, $ignore_ref));
	}

	open my $fh, ">", $README_HTML or die "Cannot write $README_HTML: $!\n";

	print $fh html_header($project_title);

	print $fh "<h1>" . html_escape($project_title) . "</h1>\n\n";
	print $fh qq(<p class="important">Do not edit this HTML file directly. Edit $INFO_CSV, then regenerate this file with 'https://github.com/JPegorino/WriteMe'.</p>\n);

	print_overview($fh, \%info, $date);

	print $fh qq(<h2>Analysis Files</h2>\n);
	print $fh qq(<p class="instruction">#~ Data and analysis outputs</p>\n);

	# Main loose files
	print_section_tree(
		$fh,
		"Main ($total_size total)",
		"",
		main_loose_files(\%tree),
		\%info,
		0,
		$ignore_ref
	);

	# raw_data directly below Main
	if (-d "raw_data") {
		my $desc = section_desc("raw_data");

		my $info_lines = raw_data_info_lines();
		$desc .= "\n" . $info_lines if $info_lines ne "";

		print_section_tree(
			$fh,
			display_section_title("raw_data", $top_size{"raw_data"}),
			$desc,
			paths_under("raw_data", \%tree),
			\%info,
			1,
			$ignore_ref
		);
	}


	# Non-standard top-level dirs as analysis subsections
	for my $analysis_dir (@{ analysis_dirs(\%tree) }) {
		my $size = human_size(dir_size_bytes($analysis_dir, $ignore_ref));
		my $desc = $info{$analysis_dir} // "";

		print_section_tree(
			$fh,
			display_section_title($analysis_dir, $size),
			$desc,
			paths_under($analysis_dir, \%tree),
			\%info,
			1,
			$ignore_ref
		);
	}

	# Temporary section
	print $fh qq(<h2>Temporary</h2>\n);
	print $fh qq(<p class="instruction">#~ Non-essential files and data kept only for reference/convenience.</p>\n);

	if (-d "temporary") {
		my $temporary_paths_ref = paths_under("temporary", \%tree);
		my @temporary_paths = grep { $_ ne "temporary" } @$temporary_paths_ref;

		if (@temporary_paths) {
			for my $sub (@{ direct_subdirs("temporary", \%tree) }) {
				my $size = human_size(dir_size_bytes($sub, $ignore_ref));
				my $desc = $info{$sub} // "";

				print_section_tree(
					$fh,
					display_section_title($sub, $size),
					$desc,
					paths_under($sub, \%tree),
					\%info,
					1,
					$ignore_ref
				);
			}

			my @loose_temp = grep {
				$_ =~ /^temporary\/[^\/]+$/ && !$tree{$_}{is_dir}
			} keys %tree;

			if (@loose_temp) {
				print_section_tree(
					$fh,
					display_section_title("temporary", $top_size{"temporary"}),
					section_desc("temporary"),
					\@loose_temp,
					\%info,
					1,
					$ignore_ref
				);
			}
		} else {
			print $fh qq(<div class="filebox">No files.</div>\n\n);
		}
	} else {
		print $fh qq(<div class="filebox">No files.</div>\n\n);
	}

	# Miscellaneous section
	print $fh qq(<h2>Miscellaneous</h2>\n);

	for my $sec (qw(data_records figures scripts protocols manuscript)) {
		next unless -d $sec;

		print_section_tree(
			$fh,
			display_section_title($sec, $top_size{$sec}),
			section_desc($sec),
			paths_under($sec, \%tree),
			\%info,
			1,
			$ignore_ref
		);
	}

	print $fh qq(<h2>Analysis Notes</h2>\n);
	print $fh qq(<p class="instruction">#~ Optional: additional information about the data, scripts or results to help with reuse.</p>\n);
	print $fh qq(<div class="filebox">) . html_escape($info{"__META__/analysis_notes"} // "# Add notes here") . qq(</div>\n);

	print $fh qq(<h2>Reproducibility Notes</h2>\n);
	print $fh qq(<p class="instruction">#~ Optional: key information for reproducing results.</p>\n);
	print $fh qq(<div class="filebox">) . html_escape($info{"__META__/reproducibility_notes"} // "# Add reproducibility notes here") . qq(</div>\n);

	print $fh qq(</body>\n</html>\n);

	close $fh;
}

sub print_overview {
	my ($fh, $info_ref, $date) = @_;
	my %info = %$info_ref;

	my $project_description = $info{"__META__/project_description"} // project_description_default();
	my $collab_info         = $info{"__META__/collaborator_information"} // "None";
	my $project_date        = $info{"__META__/project_date"} // project_dir_date();
	my $project_lead        = $info{"__META__/project_lead"} // $uun;
	my $last_updated        = $info{"__META__/readme_last_updated"} // $date;

	print $fh qq(<h2>Overview</h2>\n);

	print $fh qq(<p><strong>This directory contains:</strong> ) . html_escape($project_description) . qq(</p>\n);
	print $fh qq(<p><strong>Collaborator information:</strong> ) . html_escape($collab_info) . qq(</p>\n);
	print $fh qq(<p><strong>Project date:</strong> ) . html_escape($project_date) . qq(</p>\n);
	print $fh qq(<p><strong>Project Lead:</strong> ) . html_escape($project_lead) . qq(</p>\n);
	print $fh qq(<p><strong>README last updated:</strong> ) . html_escape($last_updated) . qq(</p>\n);
}

sub print_section_tree {
	my ($fh, $title, $desc, $paths_ref, $info_ref, $strip_prefix, $ignore_ref) = @_;

	my @paths = @$paths_ref;
	my %info = %$info_ref;

	print $fh "<h3>" . html_escape($title) . "</h3>\n";

	if (defined $desc && $desc ne "") {
		for my $line (split /\n/, $desc) {
			print $fh '<p class="instruction">' . html_escape($line) . "</p>\n";
		}
	}

	my %children;

	for my $path (@paths) {
		my $display = $path;

		if ($strip_prefix) {
			$display =~ s#^[^/]+/?##;
			next if $display eq "";
		}

		my $parent = ($display =~ m#^(.*)/[^/]+$#) ? $1 : "";

		push @{ $children{$parent} }, {
			full   => $path,
			disp   => $display,
			is_dir => -d $path ? 1 : 0,
		};
	}

	my @lines;
	emit_dir("", \%children, \%info, \@lines, $ignore_ref);

	print $fh qq(<div class="filebox">);

	if (@lines) {
		print $fh join("\n", map { html_escape($_) } @lines);
	} else {
		print $fh "No files.";
	}

	print $fh qq(</div>\n\n);
}

sub format_file_line {
	my ($indent, $name, $comment) = @_;

	my $line = $indent . $name;
	$line .= "\t\t##~~ $comment" if defined $comment && $comment ne "";

	return $line;
}

sub format_dir_line {
	my ($indent, $name, $comment) = @_;

	my $line = "";
	$line .= "\n" if length($indent // "");
	$line .= $indent . ">>> " . $name;
	$line .= "\t\t##~~ $comment" if defined $comment && $comment ne "";

	return $line;
}

sub emit_dir {
	my ($dir_disp, $children_ref, $info_ref, $lines_ref, $ignore_ref) = @_;

	my $items = $children_ref->{$dir_disp} || [];
	return unless @$items;

	my @dirs  = grep { $_->{is_dir} } @$items;
	my @files = grep { !$_->{is_dir} } @$items;

	my %ext_items;

	for my $it (@files) {
		my $ext = file_extension_group(basename($it->{disp}));
		next if $ext eq "";
		push @{ $ext_items{$ext} }, $it;
	}

	my %collapse;

	for my $ext (keys %ext_items) {
		if (should_collapse_extension_group($ext_items{$ext}, $info_ref)) {
			$collapse{$ext} = 1;
		}
	}

	# files
	for my $it (sort { lc(basename($a->{disp})) cmp lc(basename($b->{disp})) } @files) {
		my $ext = file_extension_group(basename($it->{disp}));
		next if $ext ne "" && $collapse{$ext};

		my $depth = ($it->{disp} =~ tr#/##);
		my $indent = "\t" x $depth;

		my $comment = $info_ref->{$it->{full}} // "";
		push @$lines_ref, format_file_line($indent, basename($it->{disp}), $comment);
	}

	# collapsed extension rows
	for my $ext (sort keys %collapse) {
		my $count = scalar @{ $ext_items{$ext} };
		my $comment = collapsed_comment($ext_items{$ext}, $info_ref);

		my $depth = ($dir_disp eq "") ? 0 : (($dir_disp =~ tr#/##) + 1);
		my $indent = "\t" x $depth;

		push @$lines_ref, format_file_line($indent, "$ext (x $count)", $comment);
	}

	# dirs
	for my $it (sort { lc(basename($a->{disp})) cmp lc(basename($b->{disp})) } @dirs) {
		my $depth = ($it->{disp} =~ tr#/##);
		my $indent = "\t" x $depth;

		my $comment = $info_ref->{$it->{full}} // "";
		push @$lines_ref, format_dir_line($indent, basename($it->{disp}), $comment);

		emit_dir($it->{disp}, $children_ref, $info_ref, $lines_ref, $ignore_ref);
	}
}

sub html_header {
	my ($title) = @_;

	return <<"HTML";
<!DOCTYPE html>
<html>
<head>
<meta charset="UTF-8">
<title>@{[html_escape($title)]}</title>

<style>
	body {
		font-family: Arial, Helvetica, sans-serif;
		margin: 2em;
		line-height: 1.4;
		color: #222;
	}

	h1 {
		background-color: #1f4e79;
		color: white;
		padding: 0.5em;
		font-size: 2em;
	}

	h2 {
		color: #1f4e79;
		border-bottom: 3px solid #1f4e79;
		padding-bottom: 0.2em;
		margin-top: 2em;
		font-size: 1.6em;
	}

	h3 {
		color: #111;
		margin-top: 1.6em;
		margin-bottom: 0.2em;
		font-size: 1.2em;
	}

	.instruction {
		color: #666;
		font-style: italic;
		margin-top: 0.2em;
		margin-bottom: 0.6em;
	}

	.filebox {
		font-family: Arial, Helvetica, sans-serif;
		white-space: pre;
		background-color: #f7f7f7;
		border: 1px solid #ccc;
		padding: 1em;
		overflow-x: auto;
		margin-bottom: 1em;
		tab-size: 4;
	}

	.important {
		color: #8b0000;
		font-weight: bold;
	}
</style>
</head>

<body>
HTML
}

# -----------------------------
# Display labels / descriptions
# -----------------------------

sub display_section_title {
	my ($dir_name, $size) = @_;
	my $label = prettify_label(basename($dir_name));
	return "$label ($size)";
}

sub prettify_label {
	my ($x) = @_;
	$x =~ s/_/ /g;
	$x = join(" ", map { ucfirst(lc($_)) } split(/\s+/, $x));
	return $x;
}

sub section_desc {
	my ($name) = @_;

	my %desc = (
		raw_data =>
			"#~ Raw data files.",
		data_records =>
			"#~ Miscellaneous data and analysis information, e.g. metadata, script input files, checksums, file lists, and error/output logs.",
		manuscript =>
			"#~ Paper/manuscript files.",
		figures =>
			"#~ Figures and tables (final versions may be in 'manuscript').",
		scripts =>
			"#~ General analysis scripts (excluding in-situ executable scripts to e.g. generate figures).",
		protocols =>
			"#~ Protocols and SOPs followed.",
		temporary =>
			"#~  Non-essential data or results retained for reference or convenience in the short term only.",
		legacy =>
			"#~ Data or results from previous runs that were superseded (e.g. by re-analysis on an expanded or updated dataset).",
	);

	return $desc{$name} || "";
}

sub raw_data_info_lines {	# a function to display liens from 'info.txt' under 'raw_data' in thee html.
	my $file = "raw_data/info.txt";
	return "" unless -e $file;

	open my $fh, "<", $file or do {
		warn_msg("Cannot read $file: $!");
		return "";
	};

	my @lines;
	while (my $line = <$fh>) {
		chomp $line;
		$line =~ s/\r$//;
		next if $line =~ /^\s*$/;   # skip blank lines
		push @lines, "#~ $line";    # match '#~' instruction-line style
	}
	close $fh;

	return join("\n", @lines);
}

# -----------------------------
# Path helpers
# -----------------------------

sub main_loose_files {
	my ($tree_ref) = @_;
	my %tree = %$tree_ref;

	my @paths;

	for my $path (keys %tree) {
		next if $path =~ m#/#;
		next if $path =~ /^\./;
		next if $is_standard{lc($path)};
		next if $tree{$path}{is_dir};
		push @paths, $path;
	}

	my %seen;
	my @result = grep { !$seen{$_}++ } @paths;
	return \@result;
}

sub analysis_dirs {
	my ($tree_ref) = @_;
	my %tree = %$tree_ref;

	my @dirs;

	for my $path (keys %tree) {
		next if $path =~ m#/#;
		next unless $tree{$path}{is_dir};
		next if $is_standard{lc($path)};
		push @dirs, $path;
	}

	my @result = sort { lc($a) cmp lc($b) } @dirs;
	return \@result;
}

sub direct_subdirs {
	my ($top, $tree_ref) = @_;
	my %tree = %$tree_ref;

	my @dirs = grep {
		$_ =~ /^\Q$top\E\/[^\/]+$/ && $tree{$_}{is_dir}
	} keys %tree;

	my @result = sort { lc($a) cmp lc($b) } @dirs;
	return \@result;
}

sub paths_under {
	my ($top, $tree_ref) = @_;
	my %tree = %$tree_ref;

	my @result = grep { $_ eq $top || /^\Q$top\E\// } keys %tree;
	return \@result;
}

# -----------------------------
# Extension collapsing
# -----------------------------

sub file_extension_group {
	my ($fname) = @_;
	return "" if $fname !~ /\./;

	if ($fname =~ /(\.[A-Za-z0-9]+)\.(gz|bz2|xz|zip)$/i) {
		return lc("$1.$2");
	}

	if ($fname =~ /(\.[A-Za-z0-9]+)$/) {
		return lc($1);
	}

	return "";
}

sub should_collapse_extension_group {
	my ($items_ref, $info_ref) = @_;

	my @items = @$items_ref;
	my %info = %$info_ref;

	return 0 if @items < $ext_collapse_threshold;

	my %nonblank_comments;

	for my $it (@items) {
		my $comment = $info{$it->{full}} // "";
		next if $comment eq "";
		$nonblank_comments{$comment} = 1;
	}

	return scalar(keys %nonblank_comments) <= 1;
}

sub collapsed_comment {
	my ($items_ref, $info_ref) = @_;

	my @items = @$items_ref;
	my %info = %$info_ref;

	my %nonblank_comments;

	for my $it (@items) {
		my $comment = $info{$it->{full}} // "";
		next if $comment eq "";
		$nonblank_comments{$comment} = 1;
	}

	my @comments = keys %nonblank_comments;
	return @comments ? $comments[0] : "";
}

# -----------------------------
# Sorting / names / dates / escaping
# -----------------------------

sub path_sort {
	my @a_parts = split /\//, $a;
	my @b_parts = split /\//, $b;

	for (my $i = 0; $i < @a_parts && $i < @b_parts; $i++) {
		my $cmp = lc($a_parts[$i]) cmp lc($b_parts[$i]);
		return $cmp if $cmp;
	}

	return @a_parts <=> @b_parts;
}

sub prettify_dirname {
	my ($d) = @_;

	$d =~ s#/$##;
	$d = basename($d);
	$d =~ s/_/ /g;
	$d = join(" ", map { ucfirst(lc($_)) } split(/\s+/, $d));

	return $d;
}

sub project_description_default {
	my $x = basename($dir);
	$x =~ s/_/ /g;
	return $x;
}

sub project_dir_date {
	my @stat = stat($dir);
	my $ctime = $stat[10] || time;
	return strftime("%d/%m/%Y", localtime($ctime));
}

sub html_escape {
	my ($x) = @_;
	$x = "" unless defined $x;

	$x =~ s/&/&amp;/g;
	$x =~ s/</&lt;/g;
	$x =~ s/>/&gt;/g;
	$x =~ s/"/&quot;/g;

	return $x;
}

sub get_user {
	my $u = $ENV{USER};

	if (!defined $u || $u eq "") {
		$u = `whoami 2>/dev/null`;
		chomp $u if defined $u;
	}

	$u = "unknown" if !defined $u || $u eq "";

	return $u;
}

sub today {
	return strftime("%d/%m/%Y", localtime);
}

sub timestamp {
	return strftime("%d/%m/%Y %H:%M:%S", localtime);
}
