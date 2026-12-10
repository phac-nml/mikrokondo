// Run annotate and apply QC metrics
include { QUAST } from "../../modules/local/quast_assembly.nf"
include { SEQKIT_STATS } from "../../modules/local/seqkit_stats.nf"
include { SEQKIT_FILTER } from "../../modules/local/seqkit_filter.nf"
include { CHECKM2 } from "../../modules/local/checkm2.nf"
include { CHECKM2_DOWNLOAD } from "../../modules/local/checkm2_download.nf"
include { MLST } from "../../modules/local/mlst.nf"
include { MINIMAP2_INDEX } from "../../modules/local/minimap2_index.nf"
include { MINIMAP2_MAP } from "../../modules/local/minimap2_map.nf"
include { MASK_ASSEMBLY } from "../../modules/local/mask_assembly.nf"

// TODO validate this does not cause issues in speciation
include { DETERMINE_SPECIES } from '../../subworkflows/local/determine_species'


workflow QC_ASSEMBLIES {
    take:
    assembled_reads // tuple val(meta), path(contigs), path(reads)


    main:
    versions = Channel.empty()
    reports = Channel.empty()

    top_hit = channel.empty()
    if(!params.skip_species_classification){
        // Need to move DETERMINE_SPECIES into the QC Assemblies workflow
        ch_speciation = DETERMINE_SPECIES(assembled_reads.map{
            meta, contigs, _reads -> tuple(meta, contigs)
        })
        // Have parameters for masking returned from the Determins species workflow
        top_hit = ch_speciation.top_hit
        versions = versions.mix(ch_speciation.versions)
        reports = reports.mix(ch_speciation.reports)

    }else{
        log.info "Skipping running of Kraken2 or mash for speciation"
    }

    // Masking is controlled by a predicate in the config, if it is enabled
    // and speciation is selected then organism specific settings will be used
    // otherwise a global setting can be used. Need to allow for the masking if
    // assembly QC is skipped as well. As we need a same file that is generated,
    // and a mapped file is not passed out of pilon either.
    //
    // While more computationally intesive it is probably better to just map the reads again
    // as mapping is done with the same settings for every assembly.
    // Joined reads
    if(!params.skip_assembly_masking){
        metagenomic_samples_split = assembled_reads.branch{ it ->
            metagenomic: it[0].metagenomic
            assembly: it[0].assembly
            isolate: true
        }

        metagenomic_samples_split.metagenomic.subscribe {
            it -> log.info "Masking of metagenomic assembly is not supported for sample: ${it[0].id}."
        }
        metagenomic_samples_split.assembly.subscribe {
            it -> log.info "Masking of assembly without reads is not supported for sample: ${it[0].id}."
        }

        ch_minimap2_idx = MINIMAP2_INDEX(metagenomic_samples_split.isolate.map{
                meta,  contigs, _reads -> tuple(meta, contigs)
            })
        versions.mix(ch_minimap2_idx.versions)

        reads_contig_idx = assembled_reads.join(ch_minimap2_idx.index).map{
            meta, contigs, reads, index -> tuple(meta, reads, index, contigs)
        }

        output_paf = Channel.value(false)
        ch_minimap2_mapped = MINIMAP2_MAP(reads_contig_idx, output_paf)
        ch_mapped_data = ch_minimap2_mapped.mapped_data.map {
            meta, _reads, sam, contigs -> tuple(meta, contigs, sam)
        }
        // May need to add a process to convert sam to sorted bam
        // if species classification skipped can use the default settings for masking
        if(params.skip_species_classification){
           ch_mapped_data = ch_mapped_data.map {
               meta, contigs, sam -> tuple(meta, contigs, sam, []) // default no tophit value
           }
        }else{
            // Need to get specific parameters here
            ch_mapped_data = ch_mapped_data.join(top_hit)
        }

        masked_data = MASK_ASSEMBLY(ch_mapped_data)
        assembled_reads = masked_data.output_assembly.join(metagenomic_samples_split.isolate).map{
            meta, masked, _unmasked_contigs, reads -> tuple(meta, masked, reads)
        }
        versions = versions.mix(masked_data.versions)
        // Add isolates back in
        assembled_reads = metagenomic_samples_split.metagenomic.mix(assembled_reads).mix(metagenomic_samples_split.assembly)

    }

    seqkit_stats = SEQKIT_STATS(assembled_reads)

    versions = versions.mix(seqkit_stats.versions)
    reports = reports.mix(seqkit_stats.stats.map{
        meta, _contigs, _reads, report -> tuple(meta, params.seqkit, report)
    })

    seqkit_stats_checked = seqkit_stats.stats.map{
                                meta, contigs, reads, report -> tuple(meta, contigs, reads, check_contig_length(meta, report))
                            }.branch{
                                meta, contigs, reads, passed_p ->
                                    passed: passed_p
                                    failed: true
                            }

    reports = reports.mix(seqkit_stats_checked.passed.map{
        meta, contigs, reads, passed -> tuple(meta, params.contigs_too_short, false)
    })

    reports = reports.mix(seqkit_stats_checked.failed.map{
        meta, contigs, reads, passed -> tuple(meta, params.contigs_too_short, true)
    })


    // TODO need to add in QC message channel so failed messages are collated together
    pre_checked_data = seqkit_stats_checked.passed.map{
        meta, contigs, reads, _contig_length -> tuple(meta, contigs, reads)
    }

    assemblies = pre_checked_data.map{
        meta, contigs, _reads -> tuple(meta, contigs)
      }

      // TODO need to add to docs that the Ns in the quast output maybe different after
      // length filtering as it occurs afterwards
    quast_data = QUAST(pre_checked_data)
    versions = versions.mix(quast_data.versions)
    reports = reports.mix(quast_data.quast_table.map{
        meta, report, _contigs -> tuple(meta, params.quast, report)
    })

    min_length = Channel.value(params.quast.min_contig_length)

    if(!params.skip_length_filtering_contigs){
        filtered_contigs = SEQKIT_FILTER(assemblies, min_length)
        versions = versions.mix(filtered_contigs.versions)
        assemblies = filtered_contigs.filtered_sequences
    }

    if(!params.skip_checkm){
      def ch_checkmdb = null

      if(params.download_checkm2_db && params.checkm2_db != null){
          log.warn "CheckM2 database passed and download checkm2 database selected. Using passed database: $params.checkm2_db"
          ch_checkmdb = file(params.checkm2_db, checkIfExists: true)
      }else if(params.download_checkm2_db){
          // should only run once
          checkm2_data = CHECKM2_DOWNLOAD()
          ch_checkmdb = checkm2_data.database // convert database to value channel
          versions = versions.mix(checkm2_data.versions)
      }else if(params.checkm2_db != null){
          ch_checkmdb = file(params.checkm2_db, checkIfExists: true)
      }else{
          error("CheckM2 selected to be run, but no database is selected and params.download_checkm2_db != true")
      }

      checkm_data = CHECKM2(assemblies, ch_checkmdb)

      reports = reports.mix(checkm_data.checkm_results.map{
          meta, results -> tuple(meta, params.checkm2, results)
      })
      versions = versions.mix(checkm_data.versions)
    }

    if(!params.skip_mlst){
        MLST(assemblies)
        reports = reports.mix(MLST.out.json.map{
            meta, json -> tuple(meta, params.mlst, json)
        })
        versions = versions.mix(MLST.out.versions)
    }

    emit:
    contigs_out = assemblies
    quast_data = quast_data.quast_table
    top_hit = top_hit
    reports = reports
    versions = versions
}


def check_contig_length(meta, report){
    def rows = report.splitCsv(header: true, sep: '\t')
    def row = rows[0] // Only one row out as only one sample in
    if(rows.size > 1){
        log.error "${meta.id} had multiple entries present for contig stats"
        exit 1
    }

    if(row[params.seqkit.filter_field].toLong() < params.quast.min_contig_length){
        log.warn "${meta.id} Max contig length is less than the minimum contig length specified for quast (${params.quast.min_contig_length}). Sample will not progress through the rest of the workflow."
        return false
    }
    return true

}


// need to create groovy func for getting csv data
def filter_quast_assembly(meta, csv_path){
    def quast_header = params.quast_filter.sample_header
    def rows = csv_path.splitCsv(header: true, sep: '\t')
    if(rows[0][params.quast_filter.n50_field].toLong() >= params.quast_filter.n50_value
    && rows[0][params.quast_filter.nr_contigs_field].toLong() >= params.quast_filter.nr_contigs_value){
        return true
    }
    log.info "${meta.id} did not meet assembly quality thresholds and will be excluded from further analyses."
    return false
}
